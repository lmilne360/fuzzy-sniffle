import SwiftData
import SwiftUI

/// Rate of Perceived Exertion choices offered per set, on the standard 6–10
/// half-point scale used by strength trainers.
enum RPEScale {
    /// Selectable values, ascending.
    static let values: [Double] = [6, 6.5, 7, 7.5, 8, 8.5, 9, 9.5, 10]

    /// A compact label dropping the trailing `.0` on whole numbers (`8`, `8.5`).
    static func label(_ value: Double) -> String {
        value.rounded() == value
            ? String(Int(value))
            : String(format: "%.1f", value)
    }
}

/// Identifies which field of which set currently owns the keyboard.
///
/// Hoisted to `ActiveWorkoutView` rather than local to each `SetRow` so that
/// completing a rest can move focus to a different set — possibly in another
/// exercise's row entirely. A per-row `@FocusState` has no way to reach
/// outside its own row; a shared one, passed down as a `FocusState.Binding`,
/// does (ba-84b).
struct SetFieldFocus: Hashable {
    enum Field: Hashable { case reps, weight }
    let setID: UUID
    let field: Field
}

/// Discarding incomplete sets (and exercises left empty by that) when a
/// workout finishes.
///
/// Extracted from the view so the contract — every incomplete `SetEntry`
/// (warm-ups included) is discarded, surviving sets renumber, and any
/// exercise left with zero sets is removed too, same as the view's own
/// `deleteSets(at:from:)` and `remove(_:)` — is unit-testable against
/// SwiftData models. Both `complete(at:)` call sites (the interactive Finish
/// button and the stale-session auto-end) share this so the prune step isn't
/// duplicated.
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
/// Extracted from the view so the rule is unit-testable without SwiftUI: a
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

/// The active workout-logging surface: the core loop of the app.
///
/// Drives a single in-progress `Workout` — add exercises from the library, log
/// each set as reps × weight, tap sets complete, add/remove sets, flag warm-ups,
/// and record per-exercise notes while a running timer ticks in the toolbar.
/// **Finish** stamps `finishedAt` and persists the session to history;
/// **Discard** deletes the workout entirely; the chevron **minimizes** back to
/// the tab bar, leaving the workout running so other pages stay reachable
/// mid-session — it resumes from the Workouts tab's "In Progress" section.
struct ActiveWorkoutView: View {
    @Bindable var workout: Workout

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.banePalette) private var palette
    @Environment(\.scenePhase) private var scenePhase

    /// Newest first, so ``currentBodyWeight`` is the most recently recorded
    /// value.
    @Query(sort: \BodyMeasurement.date, order: .reverse) private var bodyMeasurements: [BodyMeasurement]

    @State private var isPickingExercise = false
    @State private var isConfirmingDiscard = false
    @State private var isReorderingExercises = false
    /// Drives the blocking alert shown when Finish is tapped but no set was
    /// ever marked complete — there's nothing to save (ba-eof).
    @State private var isShowingNothingCompletedAlert = false
    /// The exercise the user is choosing a swap replacement for, driving the
    /// alternatives picker sheet. `nil` when no swap is in progress.
    @State private var swappingExercise: WorkoutExercise?

    /// The exercise the user is building a warm-up ladder for, driving the
    /// warm-up calculator sheet. `nil` when no calculator is showing.
    ///
    /// Hoisted here (rather than owned per-row by `ExerciseSection`) because a
    /// `.sheet` bound to `@State` inside a `List` `Section` can present and
    /// immediately dismiss — the section's header/content/footer are
    /// decomposed by the list renderer, so the presenting identity is
    /// unstable. Driving it from a stable ancestor, the same way
    /// `swappingExercise` already does for the swap sheet, avoids that (ba-yy0).
    @State private var warmupTarget: WorkoutExercise?

    /// Drives the between-sets rest countdown surfaced at the bottom of the
    /// view. Looked up from ``RestTimerRegistry`` rather than created fresh so
    /// a running rest survives minimizing and reopening this view.
    @State private var restTimer: RestTimerController

    /// `true` once the rest UI has been minimized to ``RestTimerMinimizedBar``
    /// (scrim tap, grabber tap, or swipe-down on ``RestTimerSheet``); `false`
    /// shows the full sheet. Presentation-layer only — `restTimer` itself is
    /// untouched by this toggle, so a rest keeps counting down either way.
    @State private var isRestSheetMinimized = false

    /// The single tick driving both the session clock and the rest timer's
    /// displayed remaining time — one timer, not two.
    @State private var now = Date()

    /// Which set's reps/weight field currently owns the keyboard, hoisted so
    /// a completed rest can move focus into a different row (see
    /// ``SetFieldFocus``).
    @FocusState private var focusedField: SetFieldFocus?

    /// Guards the "still working out?" prompt so it surfaces at most once per
    /// session rather than every time the app returns to the foreground.
    @State private var hasCheckedStaleness = false
    @State private var isShowingStaleCheck = false

    private let ticker = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    @AppStorage(RestPreferences.defaultSecondsKey)
    private var defaultRestSeconds = RestPreferences.fallbackSeconds
    @AppStorage(RestPreferences.warmupSecondsKey)
    private var warmupRestSeconds = RestPreferences.fallbackWarmupSeconds
    @AppStorage(RestPreferences.autoStartKey)
    private var autoStartRest = true

    init(workout: Workout) {
        self._workout = Bindable(wrappedValue: workout)
        self._restTimer = State(initialValue: RestTimerRegistry.shared.controller(for: workout.id))
    }

    var body: some View {
        NavigationStack {
            List {
                if workout.exercises.isEmpty {
                    emptyState
                } else {
                    ForEach(workout.orderedExercises) { workoutExercise in
                        ExerciseSection(
                            workoutExercise: workoutExercise,
                            defaultRestSeconds: defaultRestSeconds,
                            session: session,
                            superset: session.superset(for: workoutExercise),
                            focusedField: $focusedField,
                            onAddSet: {
                                session.addSet(to: workoutExercise, bodyWeight: currentBodyWeight)
                            },
                            onAddWarmupSet: {
                                session.addWarmupSet(to: workoutExercise, bodyWeight: currentBodyWeight)
                            },
                            onDeleteSets: { offsets in
                                session.deleteSets(at: offsets, from: workoutExercise)
                            },
                            onRemoveExercise: { session.removeExercise(workoutExercise) },
                            onSwap: { swappingExercise = workoutExercise },
                            onComplete: { set in startRest(for: workoutExercise, set: set) },
                            onUncomplete: { _ in restTimer.stop() },
                            onOpenWarmups: { warmupTarget = workoutExercise },
                            onSupersetWithNext: session.canSupersetWithNext(workoutExercise)
                                ? { session.supersetWithNext(workoutExercise) }
                                : nil,
                            onLeaveSuperset: workoutExercise.isInSuperset
                                ? { session.leaveSuperset(workoutExercise) }
                                : nil
                        )
                    }
                }

                Section {
                    Button {
                        isPickingExercise = true
                    } label: {
                        Label("Add Exercise", systemImage: "plus.circle.fill")
                    }
                    .tint(palette.accent)
                    .listRowBackground(palette.surface)
                }
            }
            .listRowSeparatorTint(palette.line)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(palette.bg)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.down")
                    }
                    .accessibilityLabel("Minimize workout")
                    .accessibilityHint("Returns to the app while keeping this workout in progress")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    workoutActionMenu
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Finish", action: finish)
                        .fontWeight(.semibold)
                        .tint(palette.accent)
                        .disabled(workout.exercises.isEmpty)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focusedField = nil }
                }
            }
            .sheet(isPresented: $isPickingExercise) {
                NavigationStack {
                    ExercisePickerView(onSelect: { exercise in
                        session.addExercise(exercise, bodyWeight: currentBodyWeight)
                    })
                }
            }
            .sheet(item: $swappingExercise) { workoutExercise in
                NavigationStack {
                    ExercisePickerView(
                        alternativesFor: workoutExercise.exercise,
                        title: "Swap Exercise",
                        onSelect: { session.swapExercise(workoutExercise, to: $0) }
                    )
                }
            }
            .sheet(item: $warmupTarget) { workoutExercise in
                WarmupCalculatorView(
                    initialWorkingWeight: session.warmupSeedWeight(for: workoutExercise),
                    onAdd: { warmups in session.replaceWarmups(warmups, in: workoutExercise) }
                )
            }
            .sheet(isPresented: $isReorderingExercises) {
                NavigationStack {
                    ReorderExercisesView(workout: workout) { source, destination in
                        session.moveExercises(from: source, to: destination)
                    }
                }
            }
            .confirmationDialog(
                "Discard this workout?",
                isPresented: $isConfirmingDiscard,
                titleVisibility: .visible
            ) {
                Button("Discard Workout", role: .destructive, action: discard)
                Button("Keep Logging", role: .cancel) {}
            } message: {
                Text("This workout and all its logged sets will be deleted.")
            }
            .confirmationDialog(
                "Still working out?",
                isPresented: $isShowingStaleCheck,
                titleVisibility: .visible
            ) {
                Button("End Workout", role: .destructive, action: endStaleWorkout)
                Button("Keep Going", role: .cancel) {}
            } message: {
                Text("This session has been running for a while. End it at your last logged set, or keep going.")
            }
            .alert(
                "Nothing Completed",
                isPresented: $isShowingNothingCompletedAlert
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Mark at least one set complete before finishing, or discard this workout instead.")
            }
            .safeAreaInset(edge: .top) {
                WorkoutProgressHeader(workout: workout, now: now, restTimer: restTimer, onTogglePause: togglePause)
            }
            .safeAreaInset(edge: .bottom) {
                if restTimer.isRunning && isRestSheetMinimized {
                    RestTimerMinimizedBar(controller: restTimer, now: now) {
                        isRestSheetMinimized = false
                    }
                    .transition(.move(edge: .bottom))
                }
            }
        }
        .interactiveDismissDisabled()
        .overlay {
            if restTimer.isRunning && !isRestSheetMinimized {
                let preview = restNextSetPreview()
                RestTimerSheet(
                    controller: restTimer,
                    now: now,
                    nextExercise: preview?.workoutExercise.exercise?.name,
                    nextSet: preview?.position,
                    nextSetTotal: preview?.total,
                    onMinimize: { isRestSheetMinimized = true }
                )
                .transition(.opacity)
            }
        }
        .animation(.snappy, value: restTimer.isRunning)
        .animation(.snappy, value: isRestSheetMinimized)
        .task { RestNotifications.requestAuthorization() }
        .onAppear {
            now = Date()
            refreshRestCompletionHandler()
            checkStaleness()
        }
        .onReceive(ticker) { date in
            now = date
            restTimer.tick(date)
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            now = Date()
            restTimer.tick(now)
            checkStaleness()
        }
    }

    private var emptyState: some View {
        ContentUnavailableView(
            "No Exercises",
            systemImage: "dumbbell",
            description: Text("Tap Add Exercise to start logging sets.")
        )
    }

    /// The nav row's single overflow menu — consolidates what used to be two
    /// separate icon buttons (Reorder, Discard) crowding the header next to
    /// Finish, mirroring the per-exercise ``ExerciseSection/actionMenu``.
    private var workoutActionMenu: some View {
        Menu {
            if workout.exercises.count > 1 {
                Button {
                    isReorderingExercises = true
                } label: {
                    Label("Reorder Exercises", systemImage: "arrow.up.arrow.down")
                }
            }
            Divider()
            Button(role: .destructive) {
                isConfirmingDiscard = true
            } label: {
                Label("Discard Workout", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .accessibilityLabel("Workout actions")
    }

    // MARK: - Rest timer

    /// Auto-starts the rest countdown when a set is checked complete. A
    /// per-exercise override wins; otherwise warm-up sets use the warm-up default
    /// and working sets the working default. A no-op when auto-start is disabled.
    private func startRest(for workoutExercise: WorkoutExercise, set: SetEntry) {
        guard autoStartRest else { return }
        let seconds = RestPreferences.restDuration(
            isWarmup: set.isWarmup,
            exerciseOverride: workoutExercise.exercise?.restDuration,
            workingDefault: defaultRestSeconds,
            warmupDefault: warmupRestSeconds
        )
        restTimer.start(seconds: seconds, exerciseName: workoutExercise.exercise?.name, exerciseID: workoutExercise.id)
        isRestSheetMinimized = false
        refreshRestCompletionHandler()
    }

    /// The next set to preview on ``RestTimerSheet`` while `restTimer` is
    /// running, derived from the exercise its current rest belongs to. `nil`
    /// once idle or when the rest's exercise was the workout's last one.
    private func restNextSetPreview() -> NextSet.Match? {
        guard let exerciseID = restTimer.exerciseID else { return nil }
        return session.nextSet(afterExerciseID: exerciseID)
    }

    /// (Re)binds `restTimer.onComplete` to *this* view instance.
    ///
    /// `RestTimerController` outlives any single `ActiveWorkoutView` (see
    /// ``RestTimerRegistry``), so a closure captured once at `start(...)` time
    /// would go stale if the view is minimized and a fresh instance takes its
    /// place before the rest completes — writing to that stale instance's
    /// `@FocusState` would silently do nothing. Re-deriving the closure from
    /// `restTimer.exerciseID` against the current `self` whenever this view
    /// (re)appears keeps it valid no matter which instance is showing when the
    /// rest actually completes.
    private func refreshRestCompletionHandler() {
        guard let exerciseID = restTimer.exerciseID else {
            restTimer.onComplete = nil
            return
        }
        let context = modelContext
        restTimer.onComplete = { [weak workout] in
            isRestSheetMinimized = true
            // Moves keyboard focus to the next incomplete set of the rested
            // exercise, or the next exercise's first set once it's fully logged.
            guard let workout,
                  let next = ActiveWorkoutSession(workout: workout, context: context)
                      .nextSet(afterExerciseID: exerciseID)
            else { return }
            focusedField = SetFieldFocus(setID: next.set.id, field: .reps)
        }
    }

    // MARK: - Session

    /// Every edit to the in-progress workout goes through this — it keeps
    /// set/exercise ordering and superset grouping consistent.
    private var session: ActiveWorkoutSession {
        ActiveWorkoutSession(workout: workout, context: modelContext)
    }

    /// The user's most recently recorded body weight, or `nil` if none has been
    /// entered. Seeds new sets of bodyweight exercises.
    private var currentBodyWeight: Double? {
        bodyMeasurements.first(where: { $0.weight != nil })?.weight
    }

    /// Toggles the session pause/resume state, freezing (or restoring) both
    /// the session clock and the rest timer at exactly the same instant.
    private func togglePause() {
        let date = Date()
        if workout.isPaused {
            workout.resume(at: date)
            restTimer.resume(at: date)
        } else {
            workout.pause(at: date)
            restTimer.pause(at: date)
        }
        now = date
    }

    /// Surfaces the "still working out?" prompt once per session when the
    /// workout has run past ``StaleWorkoutCheck/threshold`` without a pause.
    private func checkStaleness() {
        guard !hasCheckedStaleness, StaleWorkoutCheck.isStale(workout, at: now) else { return }
        hasCheckedStaleness = true
        isShowingStaleCheck = true
    }

    /// Ends a stale session at its last logged set's timestamp (falling back
    /// to when it started) rather than the moment the user happened to reopen
    /// the app. No user is present to dismiss a blocking alert here, so a
    /// session with nothing ever completed is discarded outright instead.
    private func endStaleWorkout() {
        complete(at: workout.lastLoggedSetTimestamp ?? workout.startedAt ?? .now, whenEmpty: discard)
    }

    /// Completes the session at `finishedAt`: prunes incomplete sets, stamps
    /// the finish time, mirrors it to Apple Health (best-effort), and drops
    /// its rest-timer controller. `whenEmpty` runs instead when nothing was
    /// ever completed.
    private func complete(at finishedAt: Date, whenEmpty: () -> Void) {
        guard WorkoutFinish.pruneIncompleteSets(in: workout, context: modelContext) else {
            whenEmpty()
            return
        }
        workout.finishedAt = finishedAt
        #if canImport(HealthKit)
        let finished = workout
        Task { await HealthKitService.shared.save(finished) }
        #endif
        RestTimerRegistry.shared.remove(workout.id)
        dismiss()
    }

    /// Completes the session now — the ordinary "Finish" action. Blocks with
    /// an alert if nothing was ever marked complete.
    private func finish() {
        complete(at: .now) { isShowingNothingCompletedAlert = true }
    }

    /// Abandons the session, deleting the workout and its cascade of children,
    /// and drops its rest-timer controller from the registry.
    private func discard() {
        RestTimerRegistry.shared.remove(workout.id)
        restTimer.stop()
        modelContext.delete(workout)
        dismiss()
    }
}

// MARK: - Progress header

/// A pinned header showing the running elapsed time, a pause/resume control,
/// a one-line status caption, and a per-exercise-segmented hairline — replaces
/// the old toolbar timer (which had no room to render its label alongside
/// Discard/Reorder/Finish and so silently collapsed to an unlabeled, inert
/// icon) and the separately-labeled exercise progress bar that used to sit
/// beneath it.
///
/// Driven entirely by `now`, supplied by the owning `ActiveWorkoutView`'s
/// single shared tick — this view has no timer of its own, and the displayed
/// value freezes exactly when `workout.isPaused` because ``Workout/elapsed(at:)``
/// stops advancing at `pausedAt` regardless of how far `now` moves on.
private struct WorkoutProgressHeader: View {
    @Bindable var workout: Workout
    let now: Date
    /// Read (not owned) to surface the "Resting …" caption state — the same
    /// controller ``RestTimerSheet`` and ``RestTimerMinimizedBar`` drive from `ActiveWorkoutView`.
    let restTimer: RestTimerController
    let onTogglePause: () -> Void

    @Environment(\.banePalette) private var palette
    @AppStorage(WeightPreferences.unitKey) private var weightUnit = WeightPreferences.fallback

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(Self.format(elapsed))
                    .font(BaneFont.display(28).monospacedDigit())
                    .foregroundStyle(palette.text)
                    .accessibilityLabel(Self.coarseAccessibilityLabel(elapsed))
                Spacer()
                pauseButton
            }
            caption
            hairline
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .background(palette.surface)
    }

    private var elapsed: TimeInterval { workout.elapsed(at: now) }

    private var pauseButton: some View {
        Button(action: onTogglePause) {
            Image(systemName: workout.isPaused ? "play.fill" : "pause.fill")
                .font(BaneFont.body(17))
                .foregroundStyle(palette.text2)
        }
        .accessibilityLabel(workout.isPaused ? "Resume workout" : "Pause workout")
    }

    // MARK: Caption

    /// One line of status — state (workout name / paused / resting) plus
    /// exercise, set, and volume tallies — mirroring the design system's
    /// `bn-wbar__caption` (mono, uppercase, tracked; bold figures a shade
    /// lighter than the rest of the line).
    private var caption: some View {
        var line = stateOrNameText
        if totalExercises > 0 {
            line = line
                + plain(" · Ex ")
                + bold("\(min(currentExerciseIndex + 1, totalExercises))")
                + plain("/\(totalExercises)")
        }
        if totalWorkingSets > 0 {
            line = line
                + plain(" · ")
                + bold("\(completedWorkingSets)")
                + plain("/\(totalWorkingSets) sets")
        }
        if workout.totalVolume > 0 {
            line = line + plain(" · ") + bold(WeightFormat.volume(workout.totalVolume, in: weightUnit))
        }
        return line
            .baneLabel()
            .foregroundStyle(palette.text3)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    /// The caption's leading segment: the workout's derived name normally,
    /// or the paused/resting state when one is active — matching the design
    /// system's mutually-exclusive `state` vs. `name` display.
    private var stateOrNameText: Text {
        if workout.isPaused {
            return Text("Paused").foregroundStyle(palette.amber)
        }
        if restTimer.isRunning {
            let remaining = TimeInterval(restTimer.remaining(at: now))
            return Text("Resting \(Self.format(remaining))").foregroundStyle(palette.accent)
        }
        return Text(workout.displayName)
    }

    private func plain(_ string: String) -> Text { Text(string) }

    private func bold(_ string: String) -> Text {
        Text(string).fontWeight(.semibold).foregroundStyle(palette.text2)
    }

    private var totalExercises: Int { workout.exercises.count }
    private var totalWorkingSets: Int { workout.workingSetCount }

    private var completedWorkingSets: Int {
        workout.exercises.reduce(0) { count, exercise in
            count + exercise.sets.lazy.filter { !$0.isWarmup && $0.completed }.count
        }
    }

    /// Index of the first exercise not yet fully logged (or `totalExercises`
    /// once every exercise is done) — backs both the caption's "Ex N/total"
    /// and the hairline's done/current/remaining split.
    private var currentExerciseIndex: Int {
        let ordered = workout.orderedExercises
        return ordered.firstIndex(where: { !isFullyLogged($0) }) ?? ordered.count
    }

    /// An exercise counts as fully logged once every one of its sets — warm-up
    /// or working — is checked complete. Exercises with no sets yet don't
    /// count, so adding a fresh exercise can't inflate the fraction.
    private func isFullyLogged(_ exercise: WorkoutExercise) -> Bool {
        !exercise.sets.isEmpty && exercise.sets.allSatisfy(\.completed)
    }

    // MARK: Hairline

    /// Per-exercise progress rule: completed exercises paint solid
    /// ``BanePalette/accent``, the current one shows accent at 40%, everything
    /// after is the muted track color — segment widths weight by each
    /// exercise's set count so a 5-set exercise reads as more of the session
    /// than a 2-set one.
    private var hairline: some View {
        let ordered = workout.orderedExercises
        let weights = ordered.map { max(1, $0.sets.count) }
        let totalWeight = max(1, weights.reduce(0, +))
        let spacing: CGFloat = 2

        return GeometryReader { geo in
            let available = max(0, geo.size.width - spacing * CGFloat(max(0, ordered.count - 1)))
            HStack(spacing: spacing) {
                ForEach(Array(ordered.enumerated()), id: \.element.id) { index, _ in
                    RoundedRectangle(cornerRadius: 1)
                        .fill(hairlineColor(index: index))
                        .frame(width: available * (Double(weights[index]) / Double(totalWeight)))
                }
            }
        }
        .frame(height: 2)
    }

    private func hairlineColor(index: Int) -> Color {
        if index < currentExerciseIndex { return palette.accent }
        if index == currentExerciseIndex { return palette.accent.opacity(0.4) }
        return palette.surface3
    }

    /// Formats the interval as `M:SS` (or `H:MM:SS` past an hour).
    static func format(_ elapsed: TimeInterval) -> String {
        let total = max(0, Int(elapsed))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    /// A minute-grained label for VoiceOver: the visible text updates every
    /// second, but this value only changes once a minute, so it reads as a
    /// live region without announcing every tick.
    static func coarseAccessibilityLabel(_ elapsed: TimeInterval) -> String {
        let totalMinutes = max(0, Int(elapsed)) / 60
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        var parts: [String] = []
        if hours > 0 { parts.append("\(hours) hour\(hours == 1 ? "" : "s")") }
        parts.append("\(minutes) minute\(minutes == 1 ? "" : "s")")
        return parts.joined(separator: " ") + " elapsed"
    }
}

// MARK: - Reorder exercises

/// A dedicated, always-in-edit-mode flat list for dragging exercises into a
/// new order — deliberately separate from the main logging list.
///
/// Reordering used to be `.onMove` directly on the main list's `ForEach`, but
/// each row there is a whole `Section` of heterogeneous, variably-sized
/// content (notes field, N sets, two buttons). SwiftUI's List move-gesture
/// geometry assumes a simple, uniform row shape; against that content it
/// produced the wrong section, mis-attributed the drag to a child row (the
/// notes field), or crashed outright. A plain list of exercise names is the
/// uniform shape `.onMove` is built for, so it drives the same
/// ``ActiveWorkoutSession/moveExercises(from:to:)`` reliably.
private struct ReorderExercisesView: View {
    @Bindable var workout: Workout
    let onMove: (IndexSet, Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.banePalette) private var palette

    var body: some View {
        List {
            ForEach(workout.orderedExercises) { workoutExercise in
                Text(workoutExercise.exercise?.name ?? "Exercise")
                    .font(BaneFont.body(16))
                    .foregroundStyle(palette.text)
                    .listRowBackground(palette.surface)
            }
            .onMove(perform: onMove)
        }
        .listRowSeparatorTint(palette.line)
        .scrollContentBackground(.hidden)
        .background(palette.bg)
        .environment(\.editMode, .constant(.active))
        .navigationTitle("Reorder Exercises")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }
}

// MARK: - Exercise section

/// One exercise within the active workout: its header, notes, set list, and an
/// add-set control.
private struct ExerciseSection: View {
    @Bindable var workoutExercise: WorkoutExercise
    /// App-wide default, shown as the fallback choice in the rest override menu.
    let defaultRestSeconds: Int
    /// The active session every set edit goes through.
    let session: ActiveWorkoutSession
    /// Superset placement for this exercise, or `nil` when it stands alone.
    let superset: SupersetContext?
    /// Which set's field owns the keyboard, hoisted to the workout level so a
    /// completed rest can move focus across rows (see ``SetFieldFocus``).
    let focusedField: FocusState<SetFieldFocus?>.Binding
    let onAddSet: () -> Void
    /// Inserts a single blank warm-up set ahead of the working sets.
    let onAddWarmupSet: () -> Void
    let onDeleteSets: (IndexSet) -> Void
    let onRemoveExercise: () -> Void
    /// Opens the alternatives picker to swap this exercise for another.
    let onSwap: () -> Void
    /// Fired with the set that was just checked complete.
    let onComplete: (SetEntry) -> Void
    /// Fired with the set that was just un-completed.
    let onUncomplete: (SetEntry) -> Void
    /// Opens the warm-up calculator sheet for this exercise.
    let onOpenWarmups: () -> Void
    /// Links this exercise with the one below into a superset. `nil` when there
    /// is no exercise below to link to.
    let onSupersetWithNext: (() -> Void)?
    /// Detaches this exercise from its superset. `nil` when it isn't in one.
    let onLeaveSuperset: (() -> Void)?

    @Environment(\.banePalette) private var palette

    var body: some View {
        Section {
            TextField(
                "Notes",
                text: $workoutExercise.notes,
                axis: .vertical
            )
            .font(BaneFont.body(16))
            .foregroundStyle(palette.text2)
            .listRowBackground(palette.surface)

            ForEach(workoutExercise.orderedSets) { set in
                SetRow(
                    set: set,
                    session: session,
                    previous: previousValues[set.id],
                    focusedField: focusedField,
                    onComplete: onComplete,
                    onUncomplete: onUncomplete
                )
                .listRowBackground(palette.surface2)
            }
            .onDelete(perform: onDeleteSets)

            Button(action: onAddSet) {
                Label("Add Set", systemImage: "plus")
                    .font(BaneFont.body(16))
                    .foregroundStyle(palette.accent)
            }
            .listRowBackground(palette.surface)

            Button(action: onAddWarmupSet) {
                Label("Add Warm-up Set", systemImage: "flame")
                    .font(BaneFont.body(16))
                    .foregroundStyle(palette.amber)
            }
            .listRowBackground(palette.surface)
        } header: {
            VStack(alignment: .leading, spacing: 6) {
                if let superset {
                    supersetBadge(superset)
                }
                HStack {
                    Text(workoutExercise.exercise?.name ?? "Exercise")
                        .baneHeading(13)
                        .foregroundStyle(palette.text2)
                    Spacer()
                    actionMenu
                }
            }
        } footer: {
            if let superset, !superset.isLast {
                Label(
                    "Alternate to the next exercise, then continue.",
                    systemImage: "arrow.triangle.2.circlepath"
                )
                .font(BaneFont.body(12))
                .textCase(nil)
            }
        }
    }

    /// What the user did last session, keyed by current set id, for the "last
    /// time" ghost values. Recomputed per render — cheap for realistic set counts.
    private var previousValues: [UUID: PreviousSession.SetValue] {
        PreviousSession.lastValues(for: workoutExercise)
    }

    /// The superset identity chip: its letter and this exercise's position
    /// within the group (e.g. "SUPERSET A · 1 of 2").
    private func supersetBadge(_ superset: SupersetContext) -> some View {
        Label(
            "Superset \(superset.letter) · \(superset.index) of \(superset.count)",
            systemImage: "link"
        )
        .font(BaneFont.mono(11, weight: .semibold))
        .textCase(nil)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(palette.steel.opacity(0.18), in: Capsule())
        .foregroundStyle(palette.steel)
        .accessibilityLabel(
            "Superset \(superset.letter), exercise \(superset.index) of \(superset.count)"
        )
    }

    /// The single overflow menu for this exercise: warm-up, swap, superset
    /// grouping, rest override, and remove — replacing what used to be five
    /// separate icon buttons crowding the header row.
    private var actionMenu: some View {
        Menu {
            Button(action: onOpenWarmups) {
                Label("Add Warm-up Sets", systemImage: "flame")
            }
            Button(action: onSwap) {
                Label("Swap Exercise", systemImage: "arrow.left.arrow.right")
            }
            if let onSupersetWithNext {
                Button(action: onSupersetWithNext) {
                    Label("Superset with Next", systemImage: "link")
                }
            }
            if let onLeaveSuperset {
                Button(role: .destructive, action: onLeaveSuperset) {
                    Label("Remove from Superset", systemImage: "minus.circle")
                }
            }
            if let exercise = workoutExercise.exercise {
                Menu {
                    Picker("Rest", selection: restBinding(for: exercise)) {
                        Text("Default (\(RestDurations.label(defaultRestSeconds)))")
                            .tag(Int?.none)
                        ForEach(RestDurations.presets, id: \.self) { seconds in
                            Text(RestDurations.label(seconds)).tag(Int?.some(seconds))
                        }
                    }
                } label: {
                    Label("Rest: \(restLabel(for: exercise))", systemImage: "timer")
                }
            }
            Divider()
            Button(role: .destructive, action: onRemoveExercise) {
                Label("Remove Exercise", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(BaneFont.body(16))
                .foregroundStyle(palette.text2)
        }
        .accessibilityLabel("Exercise actions")
    }

    /// A binding to the exercise's optional rest override for the picker.
    private func restBinding(for exercise: Exercise) -> Binding<Int?> {
        Binding(
            get: { exercise.restDuration },
            set: { exercise.restDuration = $0 }
        )
    }

    /// The header's rest chip: the override if set, otherwise the default.
    private func restLabel(for exercise: Exercise) -> String {
        RestDurations.label(exercise.restDuration ?? defaultRestSeconds)
    }
}

// MARK: - Set row

/// A single editable set: warm-up flag, set number, reps × weight fields, and a
/// tap-to-complete checkmark.
private struct SetRow: View {
    @Bindable var set: SetEntry
    /// Every mutation of `set` (completion, warm-up flag, typed values) goes
    /// through the session so ordering and suggested-value rules hold.
    let session: ActiveWorkoutSession
    /// What was performed for this set last session, or `nil` when there's no
    /// prior session to show. Drives the "last time" ghost line.
    let previous: PreviousSession.SetValue?
    /// Which set's field owns the keyboard, hoisted to the workout level (see
    /// ``SetFieldFocus``) rather than local to this row — a per-row
    /// `@FocusState` has no way to receive focus moved in from outside it,
    /// which a completed rest needs to do when it advances to the next set.
    let focusedField: FocusState<SetFieldFocus?>.Binding
    /// Called with this set when it transitions into the completed state.
    let onComplete: (SetEntry) -> Void
    /// Called with this set when it transitions out of the completed state.
    let onUncomplete: (SetEntry) -> Void

    /// The unit weights are displayed and entered in; storage stays pounds.
    @AppStorage(WeightPreferences.unitKey) private var weightUnit = WeightPreferences.fallback

    /// Drives the per-set plate-calculator sheet.
    @State private var isShowingPlateCalculator = false

    /// The weight field's live editing value while it has focus, letting the
    /// field go genuinely empty mid-edit. `TextField(value:format:)` bound
    /// directly to `set.weight` (a non-optional `Double`) can't represent "no
    /// text yet" — an empty string fails to parse, so the field re-renders
    /// from the unchanged binding and the old number appears to pop back in
    /// the instant the user deletes it (ba-wdd). Routing through this
    /// optional while focused lets the field stay blank; blurring falls back
    /// to reading `set.weight` directly, which re-seeds/commits the display.
    ///
    /// Also backs the placeholder-style auto-fill (ba-jcb): while
    /// `set.weightIsSuggested` is `true` this stays `nil` regardless of focus,
    /// so the suggested number only ever shows as placeholder text, never as
    /// a real value sitting in the field waiting to be cleared.
    @State private var weightFieldOverride: Double?

    /// Reps counterpart of ``weightFieldOverride`` — same blank-while-editing
    /// and placeholder-while-suggested behavior, for the reps field.
    @State private var repsFieldOverride: Int?

    @Environment(\.banePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            fields
                .padding(.vertical, 6)
                .background(set.completed ? palette.accentWash : .clear)
                .overlay(
                    RoundedRectangle(cornerRadius: BaneRadius.r2, style: .continuous)
                        .strokeBorder(set.completed ? palette.accent.opacity(0.32) : .clear, lineWidth: 1)
                )
                .clipShape(RoundedRectangle(cornerRadius: BaneRadius.r2, style: .continuous))
            if let previous {
                previousLabel(previous)
            }
        }
    }

    /// The editable set controls: warm-up flag, reps × weight, RPE, plates, done.
    private var fields: some View {
        HStack(spacing: 12) {
            Button {
                session.toggleWarmup(set)
            } label: {
                Text(set.isWarmup ? "W" : "\(set.order + 1)")
                    .font(BaneFont.mono(13, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .background(
                        set.isWarmup ? palette.amber.opacity(0.2) : palette.surface3,
                        in: Circle()
                    )
                    .foregroundStyle(set.isWarmup ? palette.amber : palette.text3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(set.isWarmup ? "Warm-up set" : "Working set \(set.order + 1)")
            .accessibilityHint("Toggles warm-up")

            fieldColumn(title: "Weight (\(weightUnit.abbreviation))") {
                TextField(weightPlaceholder, value: weightFieldBinding, format: .number)
                    .keyboardType(.decimalPad)
                    .focused(focusedField, equals: SetFieldFocus(setID: set.id, field: .weight))
                    .onChange(of: isWeightFieldFocused) { _, focused in
                        if focused && !set.weightIsSuggested {
                            weightFieldOverride = weightUnit.fromPounds(set.weight)
                        }
                    }
            }

            fieldColumn(title: "Reps") {
                TextField(repsPlaceholder, value: repsFieldBinding, format: .number)
                    .keyboardType(.numberPad)
                    .focused(focusedField, equals: SetFieldFocus(setID: set.id, field: .reps))
                    .onChange(of: isRepsFieldFocused) { _, focused in
                        if focused && !set.repsIsSuggested {
                            repsFieldOverride = set.reps
                        }
                    }
            }

            rpeColumn

            Button {
                isShowingPlateCalculator = true
            } label: {
                Image(systemName: "circle.grid.2x1.fill")
                    .font(BaneFont.body(17))
                    .foregroundStyle(palette.text3)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Plate calculator")
            .accessibilityHint("Breaks this weight into plates per side")

            Button {
                focusedField.wrappedValue = nil
                if session.toggleCompletion(of: set) {
                    onComplete(set)
                } else {
                    onUncomplete(set)
                }
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: BaneRadius.r1, style: .continuous)
                        .fill(set.completed ? palette.accent : .clear)
                    RoundedRectangle(cornerRadius: BaneRadius.r1, style: .continuous)
                        .strokeBorder(set.completed ? .clear : palette.lineStrong, lineWidth: 1)
                    if set.completed {
                        Image(systemName: "checkmark")
                            .font(BaneFont.heading(12))
                            .foregroundStyle(palette.onAccent)
                    }
                }
                .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(set.completed ? "Completed" : "Not completed")
        }
        .sheet(isPresented: $isShowingPlateCalculator) {
            PlateCalculatorView(initialTarget: set.weight)
        }
    }

    /// The "last time" ghost line: what the user performed for this set in their
    /// most recent session, as reps × weight in the current unit. Low-emphasis and
    /// inset past the set-number circle so it reads as a hint beneath the fields.
    private func previousLabel(_ previous: PreviousSession.SetValue) -> some View {
        let weight = WeightFormat.weight(previous.weight, in: weightUnit)
        return Text("Last time: \(previous.reps) × \(weight)")
            .font(BaneFont.mono(11))
            .foregroundStyle(palette.text3)
            .padding(.leading, 38)
            .accessibilityLabel("Last time \(previous.reps) reps at \(weight)")
    }

    /// Whether the weight field currently owns the keyboard.
    private var isWeightFieldFocused: Bool {
        focusedField.wrappedValue == SetFieldFocus(setID: set.id, field: .weight)
    }

    /// Whether the reps field currently owns the keyboard.
    private var isRepsFieldFocused: Bool {
        focusedField.wrappedValue == SetFieldFocus(setID: set.id, field: .reps)
    }

    /// The placeholder shown in the weight field: the suggested value while
    /// unconfirmed (ba-jcb), else the ordinary `"0"` empty-field prompt.
    private var weightPlaceholder: String {
        return set.weightIsSuggested ? WeightFormat.value(set.weight, in: weightUnit) : "0"
    }

    /// The placeholder shown in the reps field, mirroring ``weightPlaceholder``.
    private var repsPlaceholder: String {
        return set.repsIsSuggested ? String(set.reps) : "0"
    }

    /// The optional-`Double` view the weight `TextField` binds to: `weightFieldOverride`
    /// while focused (so clearing the text reads as `nil`, not a failed parse of the
    /// old value), `set.weight` otherwise. Writes with a real value commit immediately;
    /// a cleared field leaves `set.weight` untouched until the user types a replacement.
    ///
    /// While `set.weightIsSuggested` is `true`, this always reads `weightFieldOverride`
    /// (nil until the user types), regardless of focus — so the suggested value shows
    /// only as placeholder text, never as a real value in the field (ba-jcb). Typing a
    /// value commits it to `set.weight` and clears the suggestion flag, after which the
    /// field behaves like any other.
    private var weightFieldBinding: Binding<Double?> {
        Binding(
            get: {
                set.weightIsSuggested
                    ? weightFieldOverride
                    : (isWeightFieldFocused ? weightFieldOverride : weightUnit.fromPounds(set.weight))
            },
            set: { newValue in
                weightFieldOverride = newValue
                if let newValue {
                    session.setWeight(weightUnit.toPounds(newValue), for: set)
                }
            }
        )
    }

    /// Reps counterpart of ``weightFieldBinding`` — same suggested-placeholder
    /// and blank-while-editing behavior, for the reps field.
    private var repsFieldBinding: Binding<Int?> {
        Binding(
            get: {
                set.repsIsSuggested
                    ? repsFieldOverride
                    : (isRepsFieldFocused ? repsFieldOverride : set.reps)
            },
            set: { newValue in
                repsFieldOverride = newValue
                if let newValue {
                    session.setReps(newValue, for: set)
                }
            }
        )
    }

    /// A titled numeric entry column: a bordered box around a centered value.
    private func fieldColumn(
        title: String,
        @ViewBuilder field: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(BaneFont.mono(10))
                .textCase(.uppercase)
                .tracking(0.6)
                .foregroundStyle(palette.text3)
            field()
                .font(BaneFont.mono(15, weight: .medium))
                .foregroundStyle(palette.text)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(palette.surface3, in: RoundedRectangle(cornerRadius: BaneRadius.r2, style: .continuous))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Optional RPE picker, matching the titled column layout of reps/weight.
    /// Bounded to the 6–10 half-point scale, with a dash for "not recorded".
    private var rpeColumn: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("RPE")
                .font(BaneFont.mono(10))
                .textCase(.uppercase)
                .tracking(0.6)
                .foregroundStyle(palette.text3)
            Menu {
                Picker("RPE", selection: $set.rpe) {
                    Text("—").tag(Double?.none)
                    ForEach(RPEScale.values, id: \.self) { value in
                        Text(RPEScale.label(value)).tag(Double?.some(value))
                    }
                }
            } label: {
                Text(set.rpe.map(RPEScale.label) ?? "—")
                    .font(BaneFont.mono(15, weight: .medium))
                    .foregroundStyle(palette.text)
                    .frame(maxWidth: .infinity, minHeight: 34)
                    .background(palette.surface3, in: RoundedRectangle(cornerRadius: BaneRadius.r2, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityLabel("RPE")
        .accessibilityValue(set.rpe.map(RPEScale.label) ?? "Not set")
    }
}

#Preview {
    let container = Persistence.inMemoryContainer()
    let context = container.mainContext
    ExerciseLibrary.seedIfNeeded(in: context)

    let workout = Workout(startedAt: .now)
    context.insert(workout)
    if let bench = try? context.fetch(FetchDescriptor<Exercise>()).first {
        let we = WorkoutExercise(order: 0, exercise: bench)
        we.workout = workout
        we.sets = [
            SetEntry(order: 0, reps: 10, weight: 45, isWarmup: true),
            SetEntry(order: 1, reps: 8, weight: 135, completed: true, rpe: 8),
            SetEntry(order: 2, reps: 8, weight: 135),
        ]
        for set in we.sets { set.workoutExercise = we }
        workout.exercises = [we]
    }

    return ActiveWorkoutView(workout: workout)
        .modelContainer(container)
}
