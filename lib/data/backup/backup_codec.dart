import 'dart:convert';

import 'package:tasks_order/data/db/converters.dart';
import 'package:tasks_order/domain/model/backup.dart';
import 'package:tasks_order/domain/model/day_override.dart';
import 'package:tasks_order/domain/model/local_date.dart';
import 'package:tasks_order/domain/model/priority_labels.dart';
import 'package:tasks_order/domain/model/settings.dart';
import 'package:tasks_order/domain/model/task.dart';
import 'package:tasks_order/domain/model/task_size.dart';

/// The backup file: one JSON document, see "Backup format" in
/// docs/03 Data Model.md. Hand-written mappers (ADR-8).
///
/// Instants are ISO-8601 UTC text, calendar days `yyyy-MM-dd`.
class BackupCodec {
  const BackupCodec();

  /// Value of the `app` field: tells our files from any other JSON.
  static const appName = 'TasksOrder';

  /// Format version this app writes, and the highest one it reads.
  ///
  /// 7: a task may carry `waitingSince` and the file `agingAsOf` (D24,
  /// T-1202), both left out when empty; the version went up so that an
  /// older app refuses the file instead of losing the waiting.
  /// 6: a task may carry `allowedWeekdays` (D23, T-1004), left out for a
  /// task without the limit; the version went up so that an older app
  /// refuses the file instead of planning such a task on any day.
  /// 5: a task may carry `weight` (D21, T-804), left out for a normal
  /// task; the version went up so that an older app refuses the file instead
  /// of making every task normal.
  /// 4: a done task may carry `completedPlanDate` (T-907); the version went
  /// up so that an older app refuses the file instead of dropping it.
  /// 3: a task may carry `recurrence`, `seriesId` and `occurrenceDate` (D20);
  /// the version went up so that an older app refuses the file instead of
  /// dropping the rules. 2: a priority is a level of the ten-level table
  /// (ADR-17). 1: it was the position in the scale of the file,
  /// `1..priorityScale`; read as the level that stands at that position.
  static const version = 7;

  String encode(Backup backup) => const JsonEncoder.withIndent('  ').convert({
    'app': appName,
    'version': version,
    'exportedAt': _instant(backup.exportedAt),
    'agingAsOf': ?backup.agingAsOf?.toIso(),
    'settings': _settings(backup.settings),
    'tasks': [for (final task in backup.tasks) _task(task)],
    'dayOverrides': [
      for (final override in backup.dayOverrides)
        {
          'date': override.date.toIso(),
          'capacity': override.capacity,
          'note': ?override.note,
        },
    ],
  });

  /// Reads a backup file. Throws [BackupFormatException] when [text] is not
  /// one, is damaged, or comes from a newer version of the app.
  ///
  /// The rules of the domain objects are checked here and not left to their
  /// assertions, which a release build does not run. A priority outside the
  /// table (or, in a version 1 file, outside the scale of the file) is moved
  /// to its nearest end.
  Backup decode(String text) {
    try {
      final json = jsonDecode(text) as Map<String, dynamic>;
      _require(json['app'] == appName);
      final fileVersion = json['version'] as int;
      _require(fileVersion >= 1);
      if (fileVersion > version) {
        throw const BackupFormatException(BackupProblem.newerVersion);
      }

      final settings = _readSettings(json['settings'] as Map<String, dynamic>);
      final tasks = [
        for (final task in json['tasks'] as List<dynamic>)
          _readTask(
            task as Map<String, dynamic>,
            readPriority: fileVersion == 1
                ? (p) => PriorityLabels.fromPosition(p, settings.priorityScale)
                : (p) => p.clamp(PriorityLabels.highest, PriorityLabels.lowest),
          ),
      ];
      _require({for (final task in tasks) task.id}.length == tasks.length);
      // At most one instance of a series is active, outside the Trash and
      // with the rule (docs/03 Data Model.md).
      final activeSeries = [
        for (final task in tasks)
          if (task.recurrence != null && !task.isDone && !task.isDeleted)
            task.seriesId,
      ];
      _require(activeSeries.toSet().length == activeSeries.length);
      final overrides = [
        for (final item in json['dayOverrides'] as List<dynamic>? ?? const [])
          _readOverride(item as Map<String, dynamic>),
      ];
      _require(
        {for (final override in overrides) override.date}.length ==
            overrides.length,
      );

      return Backup(
        exportedAt: _readInstant(json['exportedAt'])!,
        settings: settings,
        tasks: tasks,
        dayOverrides: overrides,
        // A file before version 7 has none: the day rollover pass after the
        // restore starts every active task waiting on that day.
        agingAsOf: _readDate(json['agingAsOf']),
      );
    } on BackupFormatException {
      rethrow;
    } on Object {
      // Wrong JSON, a missing field, a wrong type, a broken rule.
      throw const BackupFormatException(BackupProblem.notABackup);
    }
  }

  static Map<String, Object?> _settings(Settings settings) => {
    'priorityScale': settings.priorityScale,
    'weeklyCapacity': settings.weeklyCapacity,
    'maxOverflowPerDay': settings.maxOverflowPerDay,
    'planningHorizonDays': settings.planningHorizonDays,
    'urgencySoonDays': settings.urgencySoonDays,
    'urgencyNearDays': settings.urgencyNearDays,
    'focusVisibleLimit': settings.focusVisibleLimit,
    'dayStartHour': settings.dayStartHour,
  };

  static Settings _readSettings(Map<String, dynamic> json) {
    final scale = json['priorityScale'] as int;
    final capacity = (json['weeklyCapacity'] as List<dynamic>).cast<int>();
    final overflow = json['maxOverflowPerDay'] as int;
    final horizon = json['planningHorizonDays'] as int;
    final soon = json['urgencySoonDays'] as int;
    final near = json['urgencyNearDays'] as int;
    final focusLimit = json['focusVisibleLimit'] as int;
    final dayStart = json['dayStartHour'] as int;
    _require(PriorityLabels.scales.contains(scale));
    _require(capacity.length == 7 && capacity.every((c) => c >= 0));
    _require(overflow >= 0 && overflow <= Settings.maxOverflowLimit);
    _require(horizon >= 1);
    _require(near >= 0 && near <= soon);
    _require(focusLimit >= 1);
    _require(dayStart >= 0 && dayStart <= 23);
    return Settings(
      priorityScale: scale,
      weeklyCapacity: List.unmodifiable(capacity),
      maxOverflowPerDay: overflow,
      planningHorizonDays: horizon,
      urgencySoonDays: soon,
      urgencyNearDays: near,
      focusVisibleLimit: focusLimit,
      dayStartHour: dayStart,
    );
  }

  static Map<String, Object?> _task(Task task) => {
    'id': task.id,
    'title': task.title,
    'notes': ?task.notes,
    'priority': task.priority,
    'weight': ?(task.weight == TaskSize.defaultWeight ? null : task.weight),
    'dueDate': ?task.dueDate?.toIso(),
    'isFocused': task.isFocused,
    'focusedAt': ?_instantOrNull(task.focusedAt),
    'pinnedDate': ?task.pinnedDate?.toIso(),
    'notBefore': ?task.notBefore?.toIso(),
    'waitingSince': ?task.waitingSince?.toIso(),
    'allowedWeekdays': ?switch (task.allowedWeekdays) {
      final days? => WeekdaySetConverter.toJson(days),
      null => null,
    },
    'status': task.status.name,
    'createdAt': _instant(task.createdAt),
    'updatedAt': _instant(task.updatedAt),
    'completedAt': ?_instantOrNull(task.completedAt),
    'completedOnPlan': task.completedOnPlan,
    'completedPlanDate': ?task.completedPlanDate?.toIso(),
    'deletedAt': ?_instantOrNull(task.deletedAt),
    'recurrence': ?switch (task.recurrence) {
      final rule? => RecurrenceConverter.toJson(rule),
      null => null,
    },
    'seriesId': ?task.seriesId,
    'occurrenceDate': ?task.occurrenceDate?.toIso(),
  };

  static Task _readTask(
    Map<String, dynamic> json, {
    required int Function(int priority) readPriority,
  }) {
    final id = json['id'] as String;
    final title = (json['title'] as String).trim();
    final status = TaskStatus.values.byName(json['status'] as String);
    final isFocused = json['isFocused'] as bool? ?? false;
    final focusedAt = _readInstant(json['focusedAt']);
    final completedAt = _readInstant(json['completedAt']);
    final completedOnPlan = json['completedOnPlan'] as bool? ?? false;
    _require(id.isNotEmpty && title.isNotEmpty);
    _require((status == TaskStatus.done) == (completedAt != null));
    _require(isFocused == (focusedAt != null));
    _require(!completedOnPlan || status == TaskStatus.done);
    // A file before version 5 has no weight: every task is normal.
    final weight = json['weight'] as int? ?? TaskSize.defaultWeight;
    _require(weight >= 1);
    // A file before version 6 has no allowed days: any day. An empty array,
    // a value outside 0..6 or a repeated one is refused; all seven days are
    // no limit.
    final daysJson = json['allowedWeekdays'] as List<dynamic>?;
    final days = daysJson == null
        ? null
        : WeekdaySetConverter.fromJson(daysJson);
    final allowedWeekdays = days == null || days.length == 7 ? null : days;
    final completedPlanDate = _readDate(json['completedPlanDate']);
    _require(completedPlanDate == null || status == TaskStatus.done);
    final ruleJson = json['recurrence'] as Map<String, dynamic>?;
    final recurrence = ruleJson == null
        ? null
        : RecurrenceConverter.fromJson(ruleJson);
    final seriesId = json['seriesId'] as String?;
    final occurrenceDate = _readDate(json['occurrenceDate']);
    _require(
      recurrence == null || (seriesId != null && occurrenceDate != null),
    );
    return Task(
      id: id,
      title: title,
      notes: json['notes'] as String?,
      priority: readPriority(json['priority'] as int),
      weight: weight,
      dueDate: _readDate(json['dueDate']),
      isFocused: isFocused,
      focusedAt: focusedAt,
      pinnedDate: _readDate(json['pinnedDate']),
      notBefore: _readDate(json['notBefore']),
      allowedWeekdays: allowedWeekdays,
      waitingSince: _readDate(json['waitingSince']),
      status: status,
      createdAt: _readInstant(json['createdAt'])!,
      updatedAt: _readInstant(json['updatedAt'])!,
      completedAt: completedAt,
      completedOnPlan: completedOnPlan,
      completedPlanDate: completedPlanDate,
      deletedAt: _readInstant(json['deletedAt']),
      recurrence: recurrence,
      seriesId: seriesId,
      occurrenceDate: occurrenceDate,
    );
  }

  static DayOverride _readOverride(Map<String, dynamic> json) {
    final capacity = json['capacity'] as int;
    _require(capacity >= 0);
    return DayOverride(
      date: _readDate(json['date'])!,
      capacity: capacity,
      note: json['note'] as String?,
    );
  }

  static String _instant(DateTime value) => value.toUtc().toIso8601String();

  static String? _instantOrNull(DateTime? value) =>
      value == null ? null : _instant(value);

  static DateTime? _readInstant(Object? value) =>
      value == null ? null : DateTime.parse(value as String).toUtc();

  static LocalDate? _readDate(Object? value) =>
      value == null ? null : LocalDate.parse(value as String);

  static void _require(bool condition) {
    if (!condition) throw const FormatException('not a valid backup');
  }
}
