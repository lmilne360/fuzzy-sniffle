import Foundation
import SwiftData

/// The **active session**: every edit a user makes to an in-progress workout
/// while logging it, behind one intent-level interface.
///
/// `ActiveWorkoutView` and its rows call only these intents; none of them
/// touch `order`, `supersetGroup`, or the suggested-value flags directly.
/// Each intent restores the session's invariants itself before returning:
///
/// - exercise `order` is contiguous (`0..<n`) and matches display order;
/// - each exercise's set `order` is contiguous, and warm-ups lead the
///   working sets;
/// - every superset group has two or more *contiguous* members;
/// - deleted sets/exercises are gone from the live relationship arrays
///   immediately (SwiftData only drops them on save otherwise).
///
/// A value wrapper over the `@Model` objects — observation still flows
/// through `Workout`/`WorkoutExercise`/`SetEntry` themselves, so views keep
/// using `@Bindable` on the models and can build a session per render.
@MainActor
struct ActiveWorkoutSession {
    let workout: Workout
    private let context: ModelContext

    init(workout: Workout, context: ModelContext) {
        self.workout = workout
        self.context = context
    }

    // MARK: - Exercises

    /// Appends `exercise` to the workout, seeded with one empty set so the
    /// user can start logging immediately. A bodyweight exercise's first set
    /// starts at `bodyWeight` (marked suggested) when one is recorded.
    @discardableResult
    func addExercise(_ exercise: Exercise, bodyWeight: Double?) -> WorkoutExercise {
        let workoutExercise = WorkoutExercise(order: workout.exercises.count, exercise: exercise)
        workoutExercise.workout = workout
        workout.exercises.append(workoutExercise)

        let seededWeight = BodyweightDefault.weight(for: exercise, bodyWeight: bodyWeight, fallback: 0)
        let firstSet = SetEntry(order: 0, weight: seededWeight, weightIsSuggested: seededWeight > 0)
        firstSet.workoutExercise = workoutExercise
        workoutExercise.sets.append(firstSet)
        compactExerciseOrder()
        return workoutExercise
    }

    /// Removes `workoutExercise` and its sets, renumbering the rest and
    /// dissolving any superset left with a single member.
    func removeExercise(_ workoutExercise: WorkoutExercise) {
        let removedID = workoutExercise.id
        context.delete(workoutExercise)
        // Reassign rather than rely on the deletion alone — see
        // ``deleteSets(at:from:)``.
        workout.exercises = workout.exercises.filter { $0.id != removedID }
        compactExerciseOrder()
        Supersets.normalize(workout)
    }

    /// Reorders exercises per SwiftUI `onMove` semantics, then dissolves any
    /// superset the move split apart.
    func moveExercises(from source: IndexSet, to destination: Int) {
        ExerciseReorder.move(in: workout, from: source, to: destination)
        Supersets.normalize(workout)
    }

    /// Repoints `workoutExercise` at `replacement`, keeping every logged set,
    /// the notes, and superset membership.
    func swapExercise(_ workoutExercise: WorkoutExercise, to replacement: Exercise) {
        ExerciseSwap.swap(workoutExercise, to: replacement)
    }

    // MARK: - Supersets

    /// `true` when an exercise sits below `workoutExercise` to superset with.
    func canSupersetWithNext(_ workoutExercise: WorkoutExercise) -> Bool {
        let ordered = workout.orderedExercises
        guard let index = ordered.firstIndex(where: { $0.id == workoutExercise.id }) else {
            return false
        }
        return index + 1 < ordered.count
    }

    /// Links `workoutExercise` with the exercise directly below it into a
    /// superset — extending its existing group, or creating a fresh one.
    func supersetWithNext(_ workoutExercise: WorkoutExercise) {
        let ordered = workout.orderedExercises
        guard let index = ordered.firstIndex(where: { $0.id == workoutExercise.id }),
              index + 1 < ordered.count else { return }
        let group = workoutExercise.supersetGroup ?? UUID()
        workoutExercise.supersetGroup = group
        ordered[index + 1].supersetGroup = group
        Supersets.normalize(workout)
    }

    /// Detaches `workoutExercise` from its superset, dissolving the group if
    /// only one member would remain.
    func leaveSuperset(_ workoutExercise: WorkoutExercise) {
        workoutExercise.supersetGroup = nil
        Supersets.normalize(workout)
    }

    /// Display metadata for the superset `workoutExercise` belongs to, or
    /// `nil` if it stands alone. Letters (A, B, …) are assigned top-to-bottom.
    func superset(for workoutExercise: WorkoutExercise) -> SupersetContext? {
        guard let group = workoutExercise.supersetGroup,
              let letter = supersetLetters[group] else { return nil }
        for block in workout.exerciseGroups where block.first?.supersetGroup == group {
            guard let position = block.firstIndex(where: { $0.id == workoutExercise.id }) else {
                break
            }
            return SupersetContext(letter: letter, index: position + 1, count: block.count)
        }
        return nil
    }

    /// Stable A, B, C… labels for each active superset, in display order.
    private var supersetLetters: [UUID: String] {
        var letters: [UUID: String] = [:]
        var index = 0
        for block in workout.exerciseGroups where block.count > 1 {
            guard let group = block.first?.supersetGroup else { continue }
            let scalar = UnicodeScalar(65 + min(index, 25))!
            letters[group] = String(scalar)
            index += 1
        }
        return letters
    }

    // MARK: - Sets

    /// Adds a working set to the end of `workoutExercise`, copying the last
    /// set's reps/weight as a suggested starting point (both flags set when
    /// there is a previous set). A fresh exercise's first set seeds from
    /// `bodyWeight` for bodyweight exercises, *not* marked suggested — the
    /// existing rule, preserved as-is.
    @discardableResult
    func addSet(to workoutExercise: WorkoutExercise, bodyWeight: Double?) -> SetEntry {
        let previous = workoutExercise.orderedSets.last
        let fallbackWeight = BodyweightDefault.weight(
            for: workoutExercise.exercise, bodyWeight: bodyWeight, fallback: 0
        )
        let seededWeight = previous?.weight ?? fallbackWeight
        let newSet = SetEntry(
            order: workoutExercise.sets.count,
            reps: previous?.reps ?? 0,
            weight: seededWeight,
            repsIsSuggested: previous != nil,
            weightIsSuggested: previous != nil
        )
        newSet.workoutExercise = workoutExercise
        workoutExercise.sets.append(newSet)
        restoreSetOrder(in: workoutExercise)
        return newSet
    }

    /// Inserts a single blank warm-up set at the tail of the warm-up block,
    /// ahead of the working sets (see ``ManualWarmup``).
    @discardableResult
    func addWarmupSet(to workoutExercise: WorkoutExercise, bodyWeight: Double?) -> SetEntry {
        let warmup = ManualWarmup.insert(into: workoutExercise, bodyWeight: bodyWeight)
        restoreSetOrder(in: workoutExercise)
        return warmup
    }

    /// Replaces the exercise's warm-up sets with a freshly calculated ladder,
    /// leading the working sets in ladder order. Existing warm-ups are
    /// deleted first so re-running the calculator swaps the ramp rather than
    /// stacking duplicates. A no-op for an empty ladder.
    func replaceWarmups(_ warmups: [WarmupCalculator.WarmupSet], in workoutExercise: WorkoutExercise) {
        guard !warmups.isEmpty else { return }

        let workingSets = workoutExercise.orderedSets.filter { !$0.isWarmup }
        removeSets(workoutExercise.sets.filter(\.isWarmup), from: workoutExercise)

        let newWarmups = warmups.enumerated().map { index, warmup in
            let set = SetEntry(order: index, reps: warmup.reps, weight: warmup.weight, isWarmup: true)
            set.workoutExercise = workoutExercise
            return set
        }
        workoutExercise.sets.append(contentsOf: newWarmups)

        for (offset, set) in workingSets.enumerated() {
            set.order = newWarmups.count + offset
        }
        restoreSetOrder(in: workoutExercise)
    }

    /// Weight the warm-up calculator opens on: the heaviest working set,
    /// falling back to the last logged set, then zero for a fresh exercise.
    func warmupSeedWeight(for workoutExercise: WorkoutExercise) -> Double {
        let working = workoutExercise.orderedSets.filter { !$0.isWarmup }
        return working.map(\.weight).max()
            ?? workoutExercise.orderedSets.last?.weight
            ?? 0
    }

    /// Deletes the sets at `offsets` (positions in `orderedSets`, as SwiftUI's
    /// `onDelete` reports them) and renumbers the survivors.
    func deleteSets(at offsets: IndexSet, from workoutExercise: WorkoutExercise) {
        let ordered = workoutExercise.orderedSets
        removeSets(offsets.map { ordered[$0] }, from: workoutExercise)
        restoreSetOrder(in: workoutExercise)
    }

    /// Checks `set` off (stamping `completedAt` with `date`) or un-checks it
    /// (clearing the stamp). Returns the new completion state.
    @discardableResult
    func toggleCompletion(of set: SetEntry, at date: Date = .now) -> Bool {
        set.completed.toggle()
        set.completedAt = set.completed ? date : nil
        return set.completed
    }

    /// Flips `set` between warm-up and working, re-sorting its exercise so
    /// warm-ups still lead.
    func toggleWarmup(_ set: SetEntry) {
        set.isWarmup.toggle()
        if let workoutExercise = set.workoutExercise {
            restoreSetOrder(in: workoutExercise)
        }
    }

    /// Records a typed weight (canonical pounds), confirming it: the value is
    /// no longer a suggestion.
    func setWeight(_ pounds: Double, for set: SetEntry) {
        set.weight = pounds
        set.weightIsSuggested = false
    }

    /// Records typed reps, confirming them: the value is no longer a
    /// suggestion.
    func setReps(_ reps: Int, for set: SetEntry) {
        set.reps = reps
        set.repsIsSuggested = false
    }

    // MARK: - Queries

    /// The next set to work on after `workoutExercise` (see ``NextSet``).
    func nextSet(after workoutExercise: WorkoutExercise) -> NextSet.Match? {
        NextSet.find(after: workoutExercise, in: workout)
    }

    /// The next set after the exercise with `exerciseID`, or `nil` when that
    /// exercise is gone or was the last one and is fully logged.
    func nextSet(afterExerciseID exerciseID: UUID) -> NextSet.Match? {
        guard let workoutExercise = workout.orderedExercises.first(where: { $0.id == exerciseID }) else {
            return nil
        }
        return nextSet(after: workoutExercise)
    }

    // MARK: - Invariant steps

    /// Deletes `doomed` from the context *and* from the live relationship
    /// array. `context.delete` alone leaves the entry in `sets` until the
    /// context saves, so anything reading `sets` straight after (renumbering,
    /// the next `addSet`'s `sets.count`) would still see it.
    private func removeSets(_ doomed: [SetEntry], from workoutExercise: WorkoutExercise) {
        guard !doomed.isEmpty else { return }
        let doomedIDs = Set(doomed.map(\.id))
        for set in doomed {
            context.delete(set)
        }
        workoutExercise.sets = workoutExercise.sets.filter { !doomedIDs.contains($0.id) }
    }

    /// Warm-ups lead, then working sets, each block keeping its relative
    /// order; `order` renumbered `0..<n`.
    private func restoreSetOrder(in workoutExercise: WorkoutExercise) {
        let ordered = workoutExercise.orderedSets
        let sorted = ordered.filter(\.isWarmup) + ordered.filter { !$0.isWarmup }
        for (index, set) in sorted.enumerated() where set.order != index {
            set.order = index
        }
    }

    /// Renumbers exercises `0..<n` in their current display order.
    private func compactExerciseOrder() {
        for (index, exercise) in workout.orderedExercises.enumerated() where exercise.order != index {
            exercise.order = index
        }
    }
}

// MARK: - Implementation steps

/// Insertion of a single manually-added warm-up set into an exercise.
///
/// An implementation step of ``ActiveWorkoutSession``, kept separately testable so the ordering contract — warm-ups lead, the new
/// row tails the existing warm-up block, working sets renumber to follow — is
/// unit-testable against SwiftData models.
enum ManualWarmup {
    /// Appends a blank warm-up set to `workoutExercise`, ordered at the tail of
    /// the warm-up block (ahead of the working sets), and renumbers the working
    /// sets to follow. Returns the newly inserted set.
    ///
    /// `bodyWeight` seeds the set's weight when the exercise is bodyweight (see
    /// ``BodyweightDefault``); pass `nil` when none has been recorded.
    @discardableResult
    static func insert(into workoutExercise: WorkoutExercise, bodyWeight: Double? = nil) -> SetEntry {
        let warmups = workoutExercise.orderedSets.filter(\.isWarmup)
        let workingSets = workoutExercise.orderedSets.filter { !$0.isWarmup }

        let seededWeight = BodyweightDefault.weight(
            for: workoutExercise.exercise, bodyWeight: bodyWeight, fallback: 0
        )
        let newWarmup = SetEntry(
            order: warmups.count,
            weight: seededWeight,
            isWarmup: true,
            weightIsSuggested: seededWeight > 0
        )
        newWarmup.workoutExercise = workoutExercise
        workoutExercise.sets.append(newWarmup)

        // Warm-ups lead; working sets follow the (now larger) warm-up block.
        for (offset, set) in workingSets.enumerated() {
            set.order = warmups.count + 1 + offset
        }
        return newWarmup
    }
}

/// Seeding a new set's starting weight for bodyweight exercises.
///
/// An implementation step of ``ActiveWorkoutSession``, kept separately testable so the rule — a bodyweight exercise's unset weight
/// defaults to the user's most recently recorded body weight rather than
/// zero — is unit-testable without SwiftData.
enum BodyweightDefault {
    /// The weight a freshly created set should start at. Returns `bodyWeight`
    /// when `exercise` trains bodyweight and a body weight has been recorded;
    /// otherwise returns `fallback` unchanged (typically `0`, or a copied-
    /// forward previous weight).
    static func weight(for exercise: Exercise?, bodyWeight: Double?, fallback: Double) -> Double {
        guard exercise?.isBodyweight == true, let bodyWeight else { return fallback }
        return bodyWeight
    }
}

/// Reordering exercises within an active workout via drag-to-reorder.
///
/// An implementation step of ``ActiveWorkoutSession``, kept separately testable so the contract — `order` renumbers to match the
/// dragged sequence while each exercise's own data (sets, notes, superset
/// membership) travels untouched — is unit-testable against SwiftData models
/// (ba-4j8). Superset membership travels with each exercise as-is; dissolving
/// a group the move splits apart is the caller's responsibility (see
/// ``ActiveWorkoutSession/moveExercises(from:to:)``).
enum ExerciseReorder {
    /// Moves exercises within `workout` per the standard SwiftUI `onMove`
    /// semantics (source offsets relative to the current order, landing before
    /// `destination`), renumbering `order` to match the new sequence.
    static func move(in workout: Workout, from source: IndexSet, to destination: Int) {
        var ordered = workout.orderedExercises
        ordered.move(fromOffsets: source, toOffset: destination)
        for (index, exercise) in ordered.enumerated() where exercise.order != index {
            exercise.order = index
        }
    }
}

/// Swapping an active-workout exercise for an alternative.
///
/// An implementation step of ``ActiveWorkoutSession``, kept separately testable so the contract — the referenced exercise changes
/// while the logged set structure (reps, weight, completion, warm-up flags,
/// order) is left untouched — is unit-testable against SwiftData models (ba-oy0.4).
enum ExerciseSwap {
    /// Repoints `workoutExercise` at `replacement`, keeping every logged set as
    /// it was. Only the exercise identity changes, so notes, superset grouping,
    /// and the set ladder all carry over.
    static func swap(_ workoutExercise: WorkoutExercise, to replacement: Exercise) {
        workoutExercise.exercise = replacement
    }
}

/// Enforcing the superset-membership invariant after a grouping or roster edit.
///
/// Shared by ``ActiveWorkoutSession``'s grouping and roster edits
/// (`supersetWithNext`, `leaveSuperset`, `removeExercise`, `moveExercises`)
/// and by `WorkoutFinish` (pruning exercises out from under a superset when
/// the workout finishes), so the rule lives in one place.
enum Supersets {
    /// Every group must have two or more *contiguous* members. Any run
    /// shorter than two is dissolved back to solo exercises. Run after any
    /// edit that can change grouping or membership (reordering, leaving,
    /// removing an exercise).
    static func normalize(_ workout: Workout) {
        let ordered = workout.orderedExercises
        var start = 0
        while start < ordered.count {
            guard let group = ordered[start].supersetGroup else {
                start += 1
                continue
            }
            var end = start
            while end < ordered.count && ordered[end].supersetGroup == group {
                end += 1
            }
            if end - start < 2 {
                for i in start..<end { ordered[i].supersetGroup = nil }
            }
            start = end
        }
    }
}

/// Look-up of what the user did *last time* for an exercise, surfaced as ghost
/// values beside each set while logging (Strong's signature "previous" column).
///
/// An implementation step of ``ActiveWorkoutSession``, kept separately testable so the two rules — which past session counts, and how
/// its sets line up with the current ones — are unit-testable against SwiftData
/// models. Purely read-only: it traverses existing relationships and never
/// mutates or fetches (ba-oy0.1).
enum PreviousSession {
    /// A single set's performed values from a previous session, in canonical
    /// pounds (the UI converts to the user's unit at the display boundary).
    struct SetValue: Equatable {
        let reps: Int
        /// Weight in canonical pounds — see ``WeightUnit``.
        let weight: Double
    }

    /// The working sets `exercise` was last trained with, drawn from its most
    /// recent *finished* workout other than `current`. Warm-ups are excluded and
    /// the sets come back in performed order; empty when the exercise has no
    /// prior finished session.
    static func lastWorkingSets(
        for exercise: Exercise,
        excluding current: WorkoutExercise
    ) -> [SetEntry] {
        let mostRecent = exercise.workoutExercises
            .filter { $0.id != current.id }
            .compactMap { entry -> (Date, WorkoutExercise)? in
                guard let finishedAt = entry.workout?.finishedAt else { return nil }
                return (finishedAt, entry)
            }
            .max { $0.0 < $1.0 }?
            .1
        return mostRecent?.orderedSets.filter { !$0.isWarmup } ?? []
    }

    /// Maps each current *working* set to the value performed in the same
    /// position last session, keyed by set id for the row to look up. Sets beyond
    /// last session's count — and warm-up rows — are absent, so no ghost shows.
    static func lastValues(for workoutExercise: WorkoutExercise) -> [UUID: SetValue] {
        guard let exercise = workoutExercise.exercise else { return [:] }
        let previous = lastWorkingSets(for: exercise, excluding: workoutExercise)
        guard !previous.isEmpty else { return [:] }

        var values: [UUID: SetValue] = [:]
        var index = 0
        for set in workoutExercise.orderedSets where !set.isWarmup {
            guard index < previous.count else { break }
            values[set.id] = SetValue(reps: previous[index].reps, weight: previous[index].weight)
            index += 1
        }
        return values
    }
}

/// The set to move to once a rest completes or is being previewed: the
/// resting exercise's own next incomplete set, or the next exercise's first
/// set once this one is fully logged.
///
/// An implementation step of ``ActiveWorkoutSession``, kept separately testable so this traversal — shared by rest-completion
/// focus-advance and the rest sheet's "next up" preview — is unit-testable
/// against SwiftData models and can't drift between the two call sites.
enum NextSet {
    struct Match {
        let workoutExercise: WorkoutExercise
        let set: SetEntry
        /// This set's 1-based position within `workoutExercise`'s sets.
        let position: Int
        /// Total sets in `workoutExercise`, for a "position of total" display.
        let total: Int
    }

    /// The next set to work on after `workoutExercise`, within `workout`'s
    /// exercise order. `nil` when `workoutExercise` is the workout's last
    /// exercise and it's fully logged.
    static func find(after workoutExercise: WorkoutExercise, in workout: Workout) -> Match? {
        let ordered = workoutExercise.orderedSets
        if let index = ordered.firstIndex(where: { !$0.completed }) {
            return Match(workoutExercise: workoutExercise, set: ordered[index], position: index + 1, total: ordered.count)
        }
        let exercises = workout.orderedExercises
        guard let exerciseIndex = exercises.firstIndex(where: { $0.id == workoutExercise.id }),
              exerciseIndex + 1 < exercises.count else { return nil }
        let nextExercise = exercises[exerciseIndex + 1]
        guard let firstSet = nextExercise.orderedSets.first else { return nil }
        return Match(workoutExercise: nextExercise, set: firstSet, position: 1, total: nextExercise.orderedSets.count)
    }
}

/// Display metadata describing where an exercise sits within its superset.
///
/// Built per-render from the workout's grouping so the header can show a stable
/// "Superset A · 1 of 2" chip and decide whether to prompt the user to alternate
/// to the next exercise.
struct SupersetContext {
    /// Group label assigned top-to-bottom (A, B, C…).
    let letter: String
    /// This exercise's 1-based position within the group.
    let index: Int
    /// Total number of exercises in the group.
    let count: Int

    /// `true` when this is the final exercise in the group — after it the user
    /// loops back to the top rather than alternating onward.
    var isLast: Bool { index == count }
}
