import 'package:tasks_order/domain/model/local_date.dart';

/// The stored state of turns by waiting (D24, ADR-26): `Task.waitingSince`
/// of the tasks and the day it is processed up to.
abstract interface class WaitingRepository {
  /// The day the waiting of the tasks is processed up to
  /// (`settings.aging_as_of`), then every change; null before the first
  /// pass. The plan waits until it is today or later.
  Stream<LocalDate?> watchAgingAsOf();

  /// The day rollover pass for [today] (`WaitingRollover.replay`): the tasks
  /// that were on the list of a day that has passed wait again from the
  /// next day, and the processed day becomes [today]; one transaction.
  /// Nothing happens when it is today or later already. `Task.updatedAt`
  /// stays: the user changed nothing.
  Future<void> rollover(LocalDate today);
}
