import Foundation
import SwiftData

// MARK: - Ports

/// Where a finished workout is mirrored outside the app (Apple Health in
/// production). Fire-and-forget and best-effort: the lifecycle never waits
/// on, or reacts to, the export.
@MainActor
protocol WorkoutHealthExporting {
    func export(_ workout: Workout)
}

/// The per-workout rest timers the lifecycle must keep in step with the
/// workout's own state (``RestTimerRegistry`` in production).
@MainActor
protocol WorkoutRestTimers {
    /// Freezes `workoutID`'s rest countdown at `date`.
    func pause(workoutID: UUID, at date: Date)
    /// Resumes `workoutID`'s frozen rest countdown from `date`.
    func resume(workoutID: UUID, at date: Date)
    /// Stops any running rest for `workoutID` (cancelling its pending
    /// notification) and forgets its controller. Safe to call for a workout
    /// that never had one.
    func tearDown(workoutID: UUID)
}

// MARK: - Production adapters

/// Mirrors finished workouts to Apple Health via ``HealthKitService``.
struct HealthKitWorkoutExporter: WorkoutHealthExporting {
    func export(_ workout: Workout) {
        #if canImport(HealthKit)
        Task { await HealthKitService.shared.save(workout) }
        #endif
    }
}

/// Drives the process-wide ``RestTimerRegistry``.
struct RegistryRestTimers: WorkoutRestTimers {
    func pause(workoutID: UUID, at date: Date) {
        RestTimerRegistry.shared.controller(for: workoutID).pause(at: date)
    }

    func resume(workoutID: UUID, at date: Date) {
        RestTimerRegistry.shared.controller(for: workoutID).resume(at: date)
    }

    func tearDown(workoutID: UUID) {
        RestTimerRegistry.shared.remove(workoutID)?.stop()
    }
}

// MARK: - Lifecycle

/// How an attempt to end a workout turned out.
enum WorkoutEndOutcome: Equatable {
    /// Incomplete sets were pruned, `finishedAt` stamped, the workout
    /// exported and its rest timer torn down. It's now history.
    case finished
    /// Nothing was ever marked complete, so the workout was left untouched
    /// for the caller to handle (the interactive Finish blocks with an alert).
    case nothingCompleted
    /// Nothing was ever marked complete and no user was present to decide,
    /// so the workout was deleted (stale auto-end).
    case discarded
}

/// The **workout lifecycle**: starting a workout, pausing/resuming it, and
/// every way it ends — finish, stale auto-end, discard, delete.
///
/// Each ending tears the workout's rest timer down through the same port, so
/// no path can leave an orphaned controller or a pending "rest complete"
/// notification behind. Views keep presentation (dismiss, alerts) and react
/// to the returned ``WorkoutEndOutcome``.
@MainActor
struct WorkoutLifecycle {
    private let context: ModelContext
    private let health: WorkoutHealthExporting
    private let restTimers: WorkoutRestTimers

    init(context: ModelContext, health: WorkoutHealthExporting, restTimers: WorkoutRestTimers) {
        self.context = context
        self.health = health
        self.restTimers = restTimers
    }

    /// The production lifecycle: Apple Health export and the shared
    /// rest-timer registry.
    static func live(context: ModelContext) -> WorkoutLifecycle {
        WorkoutLifecycle(context: context, health: HealthKitWorkoutExporter(), restTimers: RegistryRestTimers())
    }

    // MARK: Start

    /// Creates and inserts a blank in-progress workout started at `date`.
    @discardableResult
    func startEmpty(at date: Date = .now) -> Workout {
        let workout = Workout(startedAt: date)
        context.insert(workout)
        return workout
    }

    /// Creates and inserts a workout pre-populated from `routine` (with
    /// progressive-overload targets when the routine opts in).
    @discardableResult
    func start(from routine: Routine) -> Workout {
        let workout = Workout.fromProgressive(routine: routine, in: context)
        context.insert(workout)
        return workout
    }

    // MARK: Pause

    /// Pauses a running workout or resumes a paused one, freezing (or
    /// restoring) the session clock and its rest timer at the same instant.
    func togglePause(_ workout: Workout, at date: Date = .now) {
        if workout.isPaused {
            workout.resume(at: date)
            restTimers.resume(workoutID: workout.id, at: date)
        } else {
            workout.pause(at: date)
            restTimers.pause(workoutID: workout.id, at: date)
        }
    }

    // MARK: End

    /// Finishes `workout` at `date`: discards every incomplete set (and any
    /// exercise left empty), stamps `finishedAt`, exports it, and tears down
    /// its rest timer. Returns ``WorkoutEndOutcome/nothingCompleted`` — and
    /// changes nothing — when no set was ever completed.
    @discardableResult
    func finish(_ workout: Workout, at date: Date = .now) -> WorkoutEndOutcome {
        guard WorkoutFinish.pruneIncompleteSets(in: workout, context: context) else {
            return .nothingCompleted
        }
        workout.finishedAt = date
        health.export(workout)
        restTimers.tearDown(workoutID: workout.id)
        return .finished
    }

    /// `true` when `workout` should prompt "still working out?" at `now`
    /// (see ``StaleWorkoutCheck``).
    func isStale(_ workout: Workout, at now: Date) -> Bool {
        StaleWorkoutCheck.isStale(workout, at: now)
    }

    /// Ends a forgotten session at its last logged set (falling back to when
    /// it started) rather than now. With nothing ever completed there's no
    /// one to show an alert to, so the workout is discarded instead.
    @discardableResult
    func endStale(_ workout: Workout) -> WorkoutEndOutcome {
        let endedAt = workout.lastLoggedSetTimestamp ?? workout.startedAt ?? .now
        guard finish(workout, at: endedAt) == .finished else {
            discard(workout)
            return .discarded
        }
        return .finished
    }

    /// Abandons an in-progress workout: tears down its rest timer and deletes
    /// it with its exercises and sets.
    func discard(_ workout: Workout) {
        delete(workout)
    }

    /// Deletes any workout — in progress or finished — tearing down its rest
    /// timer first so an in-progress one leaves nothing running behind.
    func delete(_ workout: Workout) {
        restTimers.tearDown(workoutID: workout.id)
        context.delete(workout)
    }
}

// MARK: - Implementation steps

/// Discarding incomplete sets (and exercises left empty by that) when a
/// workout finishes.
///
/// An implementation step of ``WorkoutLifecycle/finish(_:at:)`` (and so of
/// ``WorkoutLifecycle/endStale(_:)``): every incomplete `SetEntry` (warm-ups
/// included) is discarded, surviving sets renumber, and any exercise left
/// with zero sets is removed too. Kept separately testable against SwiftData.
enum WorkoutFinish {
    /// Discards every incomplete set in `workout`, then removes any exercise
    /// left with zero sets, renumbering survivors and normalizing supersets
    /// (an emptied exercise can leave its former partner as a lone member).
    ///
    /// Does nothing — and returns `false` — when `workout` has no completed
    /// sets at all, since pruning would discard the entire workout. The
    /// caller decides how to handle that (block with an alert, or discard the
    /// workout outright).
    @discardableResult
    static func pruneIncompleteSets(in workout: Workout, context: ModelContext) -> Bool {
        guard workout.exercises.contains(where: { $0.sets.contains(where: \.completed) }) else {
            return false
        }

        for workoutExercise in workout.exercises {
            let surviving = workoutExercise.sets.filter(\.completed)
            for set in workoutExercise.sets where !set.completed {
                context.delete(set)
            }
            // Reassign rather than rely on the deletion alone: `sets` is a
            // live in-memory relationship array that won't drop a deleted
            // entry until the context saves, and the renumbering below reads
            // it back immediately.
            workoutExercise.sets = surviving
            // Compact remaining orders so future inserts stay contiguous.
            for (index, set) in workoutExercise.orderedSets.enumerated() where set.order != index {
                set.order = index
            }
        }

        let surviving = workout.exercises.filter { !$0.sets.isEmpty }
        guard surviving.count != workout.exercises.count else { return true }

        for workoutExercise in workout.exercises where workoutExercise.sets.isEmpty {
            context.delete(workoutExercise)
        }
        workout.exercises = surviving
        for (index, remaining) in workout.orderedExercises.enumerated() where remaining.order != index {
            remaining.order = index
        }
        // Emptying an exercise out of a superset pair may leave a lone member.
        Supersets.normalize(workout)

        return true
    }
}

/// The "still working out?" staleness check for the active-workout session
/// clock.
///
/// Backs ``WorkoutLifecycle/isStale(_:at:)``; pure, so unit-testable alone: a
/// session left running for hours with no pause reads as forgotten, not
/// genuinely ongoing — a paused session's owner has already shown they're
/// tracking it, so it's excluded (ba-84b).
enum StaleWorkoutCheck {
    /// Sessions running longer than this without ever pausing prompt to confirm.
    static let threshold: TimeInterval = 6 * 3600

    /// `true` when `workout` has been running past ``threshold`` and has never
    /// been paused.
    static func isStale(_ workout: Workout, at now: Date) -> Bool {
        guard let startedAt = workout.startedAt else { return false }
        guard workout.pausedAt == nil, workout.pausedTotal == 0 else { return false }
        return now.timeIntervalSince(startedAt) > threshold
    }
}
