import SwiftData
import XCTest
@testable import Bane

/// Sequence tests for ``ActiveWorkoutSession``: each intent must leave the
/// session's invariants intact for the *next* intent, against a real
/// in-memory SwiftData context (no save between steps, as in the app).
@MainActor
final class ActiveWorkoutSessionTests: XCTestCase {

    private var container: ModelContainer!

    override func setUp() {
        super.setUp()
        container = Persistence.inMemoryContainer()
    }

    override func tearDown() {
        container = nil
        super.tearDown()
    }

    private var context: ModelContext { container.mainContext }

    private func makeSession() -> ActiveWorkoutSession {
        let workout = Workout(startedAt: .now)
        context.insert(workout)
        return ActiveWorkoutSession(workout: workout, context: context)
    }

    private func exercise(_ name: String, bodyweight: Bool = false) -> Exercise {
        let exercise = Exercise(name: name, category: .chest, primaryMuscle: .chest, equipment: bodyweight ? .bodyweight : .barbell)
        context.insert(exercise)
        return exercise
    }

    /// An exercise with `count` working sets of 8 × `weight`, orders 0..<count.
    @discardableResult
    private func addExercise(
        _ session: ActiveWorkoutSession,
        _ name: String,
        sets count: Int = 3
    ) -> WorkoutExercise {
        let workoutExercise = session.addExercise(exercise(name), bodyWeight: nil)
        session.setReps(8, for: workoutExercise.sets[0])
        session.setWeight(100, for: workoutExercise.sets[0])
        for _ in 1..<max(count, 1) {
            session.addSet(to: workoutExercise, bodyWeight: nil)
        }
        return workoutExercise
    }

    // MARK: - Delete-then-add (suspected stale-relationship bug)

    /// Deleting the first of three sets must leave the survivors at 0/1 and
    /// gone from `sets` straight away; the next added set then lands at 2.
    func testDeleteFirstSetThenAddKeepsOrdersContiguous() {
        let session = makeSession()
        let bench = addExercise(session, "Bench")

        session.deleteSets(at: IndexSet(integer: 0), from: bench)

        XCTAssertEqual(bench.sets.count, 2)
        XCTAssertEqual(bench.orderedSets.map(\.order), [0, 1])

        session.addSet(to: bench, bodyWeight: nil)

        XCTAssertEqual(bench.orderedSets.map(\.order), [0, 1, 2])
        XCTAssertEqual(Set(bench.sets.map(\.order)).count, bench.sets.count, "duplicate set order")
    }

    /// Deleting a middle set compacts the tail.
    func testDeleteMiddleSetCompacts() {
        let session = makeSession()
        let bench = addExercise(session, "Bench", sets: 4)
        let ids = bench.orderedSets.map(\.id)

        session.deleteSets(at: IndexSet([1, 2]), from: bench)

        XCTAssertEqual(bench.orderedSets.map(\.id), [ids[0], ids[3]])
        XCTAssertEqual(bench.orderedSets.map(\.order), [0, 1])
    }

    /// Removing an exercise drops it from `exercises` immediately and
    /// renumbers the rest; a following add lands at the end.
    func testRemoveExerciseThenAddKeepsOrdersContiguous() {
        let session = makeSession()
        let first = addExercise(session, "A")
        addExercise(session, "B")
        addExercise(session, "C")

        session.removeExercise(first)

        XCTAssertEqual(session.workout.exercises.count, 2)
        XCTAssertEqual(session.workout.orderedExercises.map(\.order), [0, 1])

        let added = session.addExercise(exercise("D"), bodyWeight: nil)
        XCTAssertEqual(added.order, 2)
        XCTAssertEqual(session.workout.orderedExercises.map(\.order), [0, 1, 2])
    }

    // MARK: - Supersets

    /// Removing one member of a two-exercise superset dissolves the group.
    func testRemovingSupersetPartnerDissolvesGroup() {
        let session = makeSession()
        let a = addExercise(session, "A")
        let b = addExercise(session, "B")
        session.supersetWithNext(a)
        XCTAssertNotNil(a.supersetGroup)
        XCTAssertEqual(a.supersetGroup, b.supersetGroup)

        session.removeExercise(b)

        XCTAssertNil(a.supersetGroup)
        XCTAssertNil(session.superset(for: a))
    }

    /// Superset labels run A, B… top to bottom with 1-based positions.
    func testSupersetLabelQuery() {
        let session = makeSession()
        let a = addExercise(session, "A")
        let b = addExercise(session, "B")
        let solo = addExercise(session, "Solo")
        let c = addExercise(session, "C")
        let d = addExercise(session, "D")
        session.supersetWithNext(a)
        session.supersetWithNext(c)

        XCTAssertEqual(session.superset(for: a)?.letter, "A")
        XCTAssertEqual(session.superset(for: b)?.index, 2)
        XCTAssertEqual(session.superset(for: b)?.isLast, true)
        XCTAssertNil(session.superset(for: solo))
        XCTAssertEqual(session.superset(for: d)?.letter, "B")
        XCTAssertFalse(session.canSupersetWithNext(d))
        XCTAssertTrue(session.canSupersetWithNext(solo))
    }

    /// Moving a member away from its partner dissolves the split group.
    func testMoveSplittingSupersetDissolvesIt() {
        let session = makeSession()
        let a = addExercise(session, "A")
        let b = addExercise(session, "B")
        addExercise(session, "C")
        session.supersetWithNext(a)

        session.moveExercises(from: IndexSet(integer: 0), to: 3)

        XCTAssertNil(a.supersetGroup)
        XCTAssertNil(b.supersetGroup)
        XCTAssertEqual(session.workout.orderedExercises.map(\.order), [0, 1, 2])
    }

    /// Leaving a three-member superset keeps the remaining contiguous pair.
    func testLeaveSupersetFromEndKeepsPair() {
        let session = makeSession()
        let a = addExercise(session, "A")
        let b = addExercise(session, "B")
        let c = addExercise(session, "C")
        session.supersetWithNext(a)
        session.supersetWithNext(b)
        XCTAssertEqual(session.superset(for: c)?.count, 3)

        session.leaveSuperset(c)

        XCTAssertNil(c.supersetGroup)
        XCTAssertEqual(session.superset(for: b)?.count, 2)
    }

    // MARK: - Warm-ups

    /// Flagging a working set as a warm-up moves it ahead of the working sets.
    func testToggleWarmupResortsSoWarmupsLead() {
        let session = makeSession()
        let bench = addExercise(session, "Bench")
        let last = bench.orderedSets[2]

        session.toggleWarmup(last)

        XCTAssertEqual(bench.orderedSets.map(\.isWarmup), [true, false, false])
        XCTAssertEqual(bench.orderedSets.first?.id, last.id)
        XCTAssertEqual(bench.orderedSets.map(\.order), [0, 1, 2])

        session.toggleWarmup(last)

        XCTAssertEqual(bench.orderedSets.map(\.isWarmup), [false, false, false])
        XCTAssertEqual(bench.orderedSets.map(\.order), [0, 1, 2])
    }

    /// Re-running the warm-up calculator replaces the ladder rather than
    /// stacking, with contiguous orders and working sets following.
    func testReplaceWarmupsTwiceReplacesLadder() {
        let session = makeSession()
        let bench = addExercise(session, "Bench", sets: 2)
        let ladder = [
            WarmupCalculator.WarmupSet(percentage: 0.4, weight: 45, reps: 10),
            WarmupCalculator.WarmupSet(percentage: 0.6, weight: 65, reps: 5),
        ]

        session.replaceWarmups(ladder, in: bench)
        session.replaceWarmups(Array(ladder.prefix(1)), in: bench)

        XCTAssertEqual(bench.sets.count, 3)
        XCTAssertEqual(bench.orderedSets.map(\.isWarmup), [true, false, false])
        XCTAssertEqual(bench.orderedSets.map(\.order), [0, 1, 2])
    }

    /// Deleting a warm-up then adding one keeps warm-ups leading, contiguous.
    func testDeleteWarmupThenAddWarmupKeepsOrder() {
        let session = makeSession()
        let bench = addExercise(session, "Bench", sets: 2)
        session.addWarmupSet(to: bench, bodyWeight: nil)
        session.addWarmupSet(to: bench, bodyWeight: nil)

        session.deleteSets(at: IndexSet(integer: 0), from: bench)
        let added = session.addWarmupSet(to: bench, bodyWeight: nil)

        XCTAssertEqual(bench.sets.count, 4)
        XCTAssertEqual(bench.orderedSets.map(\.isWarmup), [true, true, false, false])
        XCTAssertEqual(bench.orderedSets.map(\.order), [0, 1, 2, 3])
        XCTAssertEqual(bench.orderedSets[1].id, added.id)
    }

    /// The calculator seeds from the heaviest working set.
    func testWarmupSeedWeightUsesHeaviestWorkingSet() {
        let session = makeSession()
        let bench = addExercise(session, "Bench", sets: 2)
        session.setWeight(140, for: bench.orderedSets[1])
        session.addWarmupSet(to: bench, bodyWeight: nil)

        XCTAssertEqual(session.warmupSeedWeight(for: bench), 140)
    }

    // MARK: - Set edits and suggested flags

    /// Added sets copy the previous set and are marked suggested; typing a
    /// value clears only that field's flag.
    func testAddSetSuggestsAndTypingConfirms() {
        let session = makeSession()
        let bench = addExercise(session, "Bench", sets: 2)
        let second = bench.orderedSets[1]

        XCTAssertEqual(second.reps, 8)
        XCTAssertEqual(second.weight, 100)
        XCTAssertTrue(second.repsIsSuggested)
        XCTAssertTrue(second.weightIsSuggested)

        session.setWeight(110, for: second)
        XCTAssertFalse(second.weightIsSuggested)
        XCTAssertTrue(second.repsIsSuggested)

        session.setReps(6, for: second)
        XCTAssertFalse(second.repsIsSuggested)
        XCTAssertEqual(second.reps, 6)
    }

    /// A bodyweight exercise's first set seeds from body weight and is
    /// marked suggested; a weighted one starts at zero, not suggested.
    func testAddExerciseSeedsBodyWeightOnlyForBodyweight() {
        let session = makeSession()
        let pushUps = session.addExercise(exercise("Push-up", bodyweight: true), bodyWeight: 180)
        let bench = session.addExercise(exercise("Bench"), bodyWeight: 180)

        XCTAssertEqual(pushUps.sets.first?.weight, 180)
        XCTAssertEqual(pushUps.sets.first?.weightIsSuggested, true)
        XCTAssertEqual(bench.sets.first?.weight, 0)
        XCTAssertEqual(bench.sets.first?.weightIsSuggested, false)
    }

    /// Toggling completion stamps and clears `completedAt`.
    func testToggleCompletionStampsCompletedAt() {
        let session = makeSession()
        let bench = addExercise(session, "Bench", sets: 1)
        let set = bench.orderedSets[0]
        let stamp = Date(timeIntervalSince1970: 1_000)

        XCTAssertTrue(session.toggleCompletion(of: set, at: stamp))
        XCTAssertEqual(set.completedAt, stamp)

        XCTAssertFalse(session.toggleCompletion(of: set, at: stamp))
        XCTAssertNil(set.completedAt)
    }

    /// The next-set query walks within the exercise, then into the next one.
    func testNextSetAfterExerciseID() {
        let session = makeSession()
        let a = addExercise(session, "A", sets: 1)
        let b = addExercise(session, "B", sets: 2)

        XCTAssertEqual(session.nextSet(afterExerciseID: a.id)?.set.id, a.orderedSets[0].id)
        session.toggleCompletion(of: a.orderedSets[0])
        XCTAssertEqual(session.nextSet(afterExerciseID: a.id)?.workoutExercise.id, b.id)
        XCTAssertNil(session.nextSet(afterExerciseID: UUID()))
    }

    /// Swapping keeps the logged sets.
    func testSwapKeepsSets() {
        let session = makeSession()
        let bench = addExercise(session, "Bench", sets: 2)
        let replacement = exercise("Dips")

        session.swapExercise(bench, to: replacement)

        XCTAssertEqual(bench.exercise?.name, "Dips")
        XCTAssertEqual(bench.sets.count, 2)
    }
}
