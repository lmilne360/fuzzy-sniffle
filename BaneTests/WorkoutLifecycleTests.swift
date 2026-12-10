import SwiftData
import XCTest
@testable import Bane

/// Tests for ``WorkoutLifecycle`` through fake ports: every way a workout
/// ends must tear its rest timer down, and only a real finish exports.
@MainActor
final class WorkoutLifecycleTests: XCTestCase {

    private final class FakeHealth: WorkoutHealthExporting {
        var exported: [UUID] = []
        func export(_ workout: Workout) { exported.append(workout.id) }
    }

    private final class FakeRestTimers: WorkoutRestTimers {
        enum Call: Equatable {
            case pause(UUID, Date)
            case resume(UUID, Date)
            case tearDown(UUID)
        }
        var calls: [Call] = []
        func pause(workoutID: UUID, at date: Date) { calls.append(.pause(workoutID, date)) }
        func resume(workoutID: UUID, at date: Date) { calls.append(.resume(workoutID, date)) }
        func tearDown(workoutID: UUID) { calls.append(.tearDown(workoutID)) }
    }

    private var container: ModelContainer!
    private var health: FakeHealth!
    private var restTimers: FakeRestTimers!
    private var lifecycle: WorkoutLifecycle!

    override func setUp() {
        super.setUp()
        container = Persistence.inMemoryContainer()
        health = FakeHealth()
        restTimers = FakeRestTimers()
        lifecycle = WorkoutLifecycle(context: container.mainContext, health: health, restTimers: restTimers)
    }

    override func tearDown() {
        lifecycle = nil
        container = nil
        super.tearDown()
    }

    private var context: ModelContext { container.mainContext }

    /// A started workout with one exercise holding sets completed at the
    /// given timestamps (`nil` = incomplete).
    private func workout(started: Date = Date(timeIntervalSince1970: 0), completedAt stamps: [Date?]) -> Workout {
        let workout = lifecycle.startEmpty(at: started)
        let workoutExercise = WorkoutExercise(order: 0)
        workoutExercise.workout = workout
        workout.exercises.append(workoutExercise)
        for (index, stamp) in stamps.enumerated() {
            let set = SetEntry(order: index, completed: stamp != nil)
            set.completedAt = stamp
            set.workoutExercise = workoutExercise
            workoutExercise.sets.append(set)
        }
        return workout
    }

    private func allWorkouts() -> [Workout] {
        (try? context.fetch(FetchDescriptor<Workout>())) ?? []
    }

    // MARK: - Finish

    func testFinishExportsStampsAndTearsDownRestTimer() {
        let workout = workout(completedAt: [Date(timeIntervalSince1970: 60), nil])
        let finishedAt = Date(timeIntervalSince1970: 600)

        let outcome = lifecycle.finish(workout, at: finishedAt)

        XCTAssertEqual(outcome, .finished)
        XCTAssertEqual(workout.finishedAt, finishedAt)
        XCTAssertEqual(workout.exercises.first?.sets.count, 1, "incomplete set pruned")
        XCTAssertEqual(health.exported, [workout.id])
        XCTAssertEqual(restTimers.calls, [.tearDown(workout.id)])
    }

    func testFinishWithNothingCompletedLeavesWorkoutUntouched() {
        let workout = workout(completedAt: [nil, nil])

        let outcome = lifecycle.finish(workout)

        XCTAssertEqual(outcome, .nothingCompleted)
        XCTAssertNil(workout.finishedAt)
        XCTAssertEqual(workout.exercises.first?.sets.count, 2)
        XCTAssertTrue(health.exported.isEmpty)
        XCTAssertTrue(restTimers.calls.isEmpty)
        XCTAssertEqual(allWorkouts().count, 1)
    }

    // MARK: - Stale end

    func testEndStaleFinishesAtLastLoggedSet() {
        let last = Date(timeIntervalSince1970: 900)
        let workout = workout(completedAt: [Date(timeIntervalSince1970: 300), last, nil])

        let outcome = lifecycle.endStale(workout)

        XCTAssertEqual(outcome, .finished)
        XCTAssertEqual(workout.finishedAt, last)
        XCTAssertEqual(health.exported, [workout.id])
        XCTAssertEqual(restTimers.calls, [.tearDown(workout.id)])
    }

    func testEndStaleWithNothingCompletedDiscards() {
        let workout = workout(completedAt: [nil])
        let id = workout.id

        let outcome = lifecycle.endStale(workout)

        XCTAssertEqual(outcome, .discarded)
        XCTAssertTrue(health.exported.isEmpty)
        XCTAssertEqual(restTimers.calls, [.tearDown(id)])
        XCTAssertTrue(allWorkouts().isEmpty)
    }

    func testIsStaleDelegatesToThreshold() {
        let start = Date(timeIntervalSince1970: 0)
        let workout = workout(started: start, completedAt: [nil])

        XCTAssertFalse(lifecycle.isStale(workout, at: start.addingTimeInterval(3600)))
        XCTAssertTrue(lifecycle.isStale(workout, at: start.addingTimeInterval(7 * 3600)))
    }

    // MARK: - Discard / delete

    func testDiscardDeletesAndTearsDownRestTimer() {
        let workout = workout(completedAt: [Date(timeIntervalSince1970: 60)])
        let id = workout.id

        lifecycle.discard(workout)

        XCTAssertEqual(restTimers.calls, [.tearDown(id)])
        XCTAssertTrue(health.exported.isEmpty)
        XCTAssertTrue(allWorkouts().isEmpty)
    }

    /// Deleting an in-progress workout from the history list must not
    /// orphan its rest timer (the bug this module fixes by construction).
    func testDeleteInProgressWorkoutTearsDownRestTimer() {
        let workout = workout(completedAt: [nil])
        let id = workout.id

        lifecycle.delete(workout)

        XCTAssertEqual(restTimers.calls, [.tearDown(id)])
        XCTAssertTrue(allWorkouts().isEmpty)
    }

    // MARK: - Pause

    func testTogglePauseKeepsWorkoutAndRestTimerInStep() {
        let workout = workout(completedAt: [nil])
        let pausedAt = Date(timeIntervalSince1970: 100)
        let resumedAt = Date(timeIntervalSince1970: 160)

        lifecycle.togglePause(workout, at: pausedAt)
        XCTAssertTrue(workout.isPaused)

        lifecycle.togglePause(workout, at: resumedAt)
        XCTAssertFalse(workout.isPaused)
        XCTAssertEqual(workout.pausedTotal, 60)
        XCTAssertEqual(restTimers.calls, [.pause(workout.id, pausedAt), .resume(workout.id, resumedAt)])
    }

    // MARK: - Production adapter

    /// The registry adapter's tear-down drops the controller, so the next
    /// lookup hands back a fresh one.
    func testRegistryAdapterTearDownForgetsController() {
        let id = UUID()
        let original = RestTimerRegistry.shared.controller(for: id)

        RegistryRestTimers().tearDown(workoutID: id)

        XCTAssertFalse(RestTimerRegistry.shared.controller(for: id) === original)
        RestTimerRegistry.shared.remove(id)
    }
}
