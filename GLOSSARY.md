# Glossary

Domain terms used in Bane's code, tests and docs.

**Workout** — One training session: exercises, each with ordered sets. It is *in progress* until `finishedAt` is stamped, then it is *history*.

**Active session** — The editing of one in-progress workout while it is logged: adding and removing exercises and sets, warm-ups, supersets, completion and typed values. `ActiveWorkoutSession` is the only way views change it, and it keeps the ordering and superset rules true after every edit.

**Workout lifecycle** — How a workout starts, pauses and resumes, and ends: finished, ended as stale, discarded, or deleted. `WorkoutLifecycle` owns these steps, so each ending exports to Apple Health only when it should and always tears down the workout's rest timer.

**Working set** — A set that counts toward volume, records and the "previous" column.

**Warm-up set** — A lighter set flagged `isWarmup`, done before the working sets. Warm-ups always come first in an exercise's set order.

**Warm-up ladder** — The warm-up sets the warm-up calculator builds, rising toward the working weight. Running the calculator again replaces the ladder; it does not add to it.

**Superset** — Two or more exercises next to each other, done in alternation, that share a `supersetGroup`. A group with fewer than two members next to each other is dissolved.

**Suggested value** — Reps or weight filled in for the user (copied from the previous set, the routine or body weight) and shown as placeholder text until the user types over it (`repsIsSuggested` / `weightIsSuggested`).

**Rest timer** — The countdown between sets. Each in-progress workout has one, kept in the rest-timer registry so it survives minimizing the workout screen.

**Stale workout** — An in-progress workout that has run more than six hours and was never paused. The app asks "still working out?" and, if the user ends it, finishes it at the time of the last logged set.

**Finish** — Ending a workout on purpose: incomplete sets (and exercises left empty) are dropped, `finishedAt` is stamped, and the workout is exported. If nothing was completed, nothing changes and the user is asked to log a set or discard.

**Discard** — Abandoning an in-progress workout: it is deleted along with its sets.
