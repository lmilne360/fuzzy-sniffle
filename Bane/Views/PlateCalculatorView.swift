import SwiftUI

/// A sheet that breaks a target barbell weight down into the plates to hang on
/// each side of the bar.
///
/// Seeded with a starting weight (e.g. the weight of the set it was opened
/// from), it recomputes live as the target, bar, or available plates change.
/// Bar weight and the on-hand plate set persist via `AppStorage` so the setup
/// carries across sessions.
struct PlateCalculatorView: View {
    /// Weight the sheet opens on — typically the set's logged weight.
    let initialTarget: Double

    @Environment(\.dismiss) private var dismiss
    @Environment(\.banePalette) private var palette

    @State private var target: Double
    @State private var isEditingPlates = false

    @AppStorage(PlatePreferences.barWeightKey)
    private var barWeight = PlatePreferences.fallbackBarWeight
    @AppStorage(PlatePreferences.availablePlatesKey)
    private var availablePlatesRaw = PlatePreferences.encode(PlatePreferences.fallbackPlates)

    /// The unit weights are displayed and entered in. The plate/bar inventory
    /// stays canonical pounds — the solver and stored denominations are lb; only
    /// the on-screen numbers convert (ba-w6o).
    @AppStorage(WeightPreferences.unitKey) private var weightUnit = WeightPreferences.fallback

    init(initialTarget: Double) {
        self.initialTarget = initialTarget
        _target = State(initialValue: initialTarget)
    }

    private var plates: [Double] {
        PlatePreferences.decode(availablePlatesRaw)
    }

    private var loadout: PlateCalculator.Loadout {
        PlateCalculator.solve(target: target, barWeight: barWeight, plates: plates)
    }

    var body: some View {
        NavigationStack {
            Form {
                targetSection
                barSection
                breakdownSection
                platesSection
            }
            .scrollContentBackground(.hidden)
            .background(palette.bg)
            .navigationTitle("Plate Calculator")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(isPresented: $isEditingPlates) {
                AvailablePlatesEditor(availablePlatesRaw: $availablePlatesRaw)
            }
        }
    }

    // MARK: - Sections

    private var targetSection: some View {
        Section("Target weight (\(weightUnit.abbreviation))") {
            HStack {
                TextField("0", value: $target.weightDisplay(in: weightUnit), format: .number)
                    .keyboardType(.decimalPad)
                    .font(BaneFont.mono(22).monospacedDigit())
                Stepper(
                    "Target weight",
                    value: $target,
                    in: 0...10_000,
                    step: smallestPlateStep
                )
                .labelsHidden()
            }
        }
    }

    private var barSection: some View {
        Section("Bar") {
            Picker("Bar weight", selection: $barWeight) {
                ForEach(PlatePreferences.barPresets, id: \.self) { weight in
                    Text(weight == 0 ? "None" : WeightFormat.value(weight, in: weightUnit))
                        .tag(weight)
                }
            }
            .pickerStyle(.segmented)
        }
    }

    @ViewBuilder
    private var breakdownSection: some View {
        Section("Per side") {
            if loadout.isBelowBar {
                Label(
                    "Target is below the \(WeightFormat.weight(barWeight, in: weightUnit)) bar.",
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(palette.text2)
                .font(BaneFont.body())
            } else if loadout.perSide.isEmpty {
                Text("Just the bar — no plates needed.")
                    .foregroundStyle(palette.text2)
                    .font(BaneFont.body())
            } else {
                PlateStackView(placements: loadout.perSide, unit: weightUnit)
                    .padding(.vertical, 4)

                ForEach(loadout.perSide) { placement in
                    HStack {
                        Text("\(placement.count) ×")
                            .font(BaneFont.mono(15).monospacedDigit())
                            .foregroundStyle(palette.text2)
                        Text(WeightFormat.value(placement.plate, in: weightUnit))
                            .font(BaneFont.mono(15))
                            .foregroundStyle(palette.text)
                        Spacer()
                        Text("\(WeightFormat.weight(placement.plate * Double(placement.count), in: weightUnit)) / side")
                            .foregroundStyle(palette.text2)
                            .font(BaneFont.mono(14).monospacedDigit())
                    }
                }
            }

            if !loadout.isExact && !loadout.isBelowBar {
                Label(
                    "Closest with your plates: \(WeightFormat.weight(loadout.achieved, in: weightUnit)) "
                        + "(\(WeightFormat.weight(loadout.remainder, in: weightUnit)) short).",
                    systemImage: "info.circle"
                )
                .font(BaneFont.body(12))
                .foregroundStyle(palette.text2)
            }
        }
    }

    private var platesSection: some View {
        Section {
            Button {
                isEditingPlates = true
            } label: {
                HStack {
                    Label("Available plates", systemImage: "slider.horizontal.3")
                        .foregroundStyle(palette.text)
                    Spacer()
                    Text(plates.map { WeightFormat.value($0, in: weightUnit) }.joined(separator: ", "))
                        .foregroundStyle(palette.text2)
                        .font(BaneFont.mono(12))
                        .lineLimit(1)
                }
            }
        }
    }

    /// Stepper increment: the smallest plate loads ±2× that plate onto the bar.
    private var smallestPlateStep: Double {
        (plates.min().map { $0 * 2 }) ?? 5
    }
}

// MARK: - Plate stack visualization

/// A simple side-on rendering of the plates on one side of the bar, heaviest
/// nearest the collar. Widths scale with denomination so the stack reads at a
/// glance.
private struct PlateStackView: View {
    let placements: [PlateCalculator.Placement]
    /// Unit for the plate labels; the stored denominations remain pounds.
    let unit: WeightUnit

    @Environment(\.banePalette) private var palette

    private var heaviest: Double {
        placements.map(\.plate).max() ?? 1
    }

    var body: some View {
        HStack(alignment: .center, spacing: 3) {
            // The bar sleeve.
            Capsule()
                .fill(palette.lineStrong)
                .frame(width: 16, height: 6)

            ForEach(placements) { placement in
                ForEach(0..<placement.count, id: \.self) { _ in
                    plate(placement.plate)
                }
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private func plate(_ weight: Double) -> some View {
        let scale = 0.45 + 0.55 * (weight / heaviest)
        return RoundedRectangle(cornerRadius: 3)
            .fill(palette.accent.gradient)
            .frame(width: 14, height: 54 * scale)
            .overlay(
                Text(WeightFormat.value(weight, in: unit))
                    .font(BaneFont.mono(8, weight: .bold))
                    .foregroundStyle(palette.onAccent)
                    .rotationEffect(.degrees(-90))
                    .fixedSize()
            )
    }

    private var accessibilitySummary: String {
        let parts = placements.map {
            "\($0.count) times \(WeightFormat.weight($0.plate, in: unit))"
        }
        return "Per side: " + parts.joined(separator: ", ")
    }
}

// MARK: - Available plates editor

/// A sheet for toggling which plate denominations are on hand.
private struct AvailablePlatesEditor: View {
    @Binding var availablePlatesRaw: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.banePalette) private var palette

    /// Unit for the plate labels; the stored denominations remain pounds.
    @AppStorage(WeightPreferences.unitKey) private var weightUnit = WeightPreferences.fallback

    private var selected: Set<Double> {
        Set(PlatePreferences.decode(availablePlatesRaw))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(PlatePreferences.selectablePlates, id: \.self) { plate in
                        Button {
                            toggle(plate)
                        } label: {
                            HStack {
                                Text(WeightFormat.weight(plate, in: weightUnit))
                                    .foregroundStyle(palette.text)
                                Spacer()
                                if selected.contains(plate) {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(palette.accent)
                                }
                            }
                        }
                    }
                } footer: {
                    Text("Plates you have on hand. The calculator only loads these.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(palette.bg)
            .navigationTitle("Available Plates")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    /// Flips a denomination on or off, keeping at least one plate selected so
    /// the calculator always has something to work with.
    private func toggle(_ plate: Double) {
        var plates = selected
        if plates.contains(plate) {
            guard plates.count > 1 else { return }
            plates.remove(plate)
        } else {
            plates.insert(plate)
        }
        availablePlatesRaw = PlatePreferences.encode(Array(plates))
    }
}

#Preview {
    PlateCalculatorView(initialTarget: 185)
}
