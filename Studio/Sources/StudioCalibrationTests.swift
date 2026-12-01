import SwiftUI

/// Desktop's Calibration menu tests (Plater::calib_*): each makes a new
/// project with a test model, and slicing varies one value by height.
enum StudioCalibrationTest: String, CaseIterable, Identifiable, Sendable {
    case temperature, flowRate, pressureAdvance, retraction, maxVolumetricSpeed, vfa

    var id: String { rawValue }

    var title: String {
        switch self {
        case .temperature: return "Temperature"
        case .flowRate: return "Flow rate"
        case .pressureAdvance: return "Pressure advance"
        case .retraction: return "Retraction test"
        case .maxVolumetricSpeed: return "Max flowrate"
        case .vfa: return "VFA"
        }
    }

    var symbol: String {
        switch self {
        case .temperature: return "thermometer.medium"
        case .flowRate: return "drop"
        case .pressureAdvance: return "gauge.with.dots.needle.33percent"
        case .retraction: return "arrow.uturn.backward"
        case .maxVolumetricSpeed: return "speedometer"
        case .vfa: return "waveform.path"
        }
    }

    /// The engine's mode (pressure advance has two methods).
    var mode: String {
        switch self {
        case .temperature: return "temperature"
        case .flowRate: return "flow_rate"
        case .pressureAdvance: return "pa_tower"
        case .retraction: return "retraction"
        case .maxVolumetricSpeed: return "vol_speed"
        case .vfa: return "vfa"
        }
    }

    /// What it prints and how to read the result.
    var help: String {
        switch self {
        case .temperature: return "A tower of 10 mm blocks, each 5 °C cooler going up. Pick the block that looks best and use its temperature."
        case .flowRate: return "Pass 1 prints blocks from −20 % to +20 % flow; pick the smoothest top. Set that flow ratio on the filament, then run Pass 2 for the fine steps."
        case .pressureAdvance: return "The pressure advance value rises with height (Tower), line by line (Line) or chevron by chevron (Pattern). Pick the sharpest corners and set that value on the filament."
        case .retraction: return "A tower whose retraction length grows with height. Pick the height with the least stringing: length = start + height × step."
        case .maxVolumetricSpeed: return "A tall wall printed in vase mode, faster with height, until the hot end can't melt enough. Find the height where the wall starts to fail (the grooves are 2 mm apart): its max volumetric speed = start + height × step. Set a little less than that on the filament."
        case .vfa: return "A thin wall printed faster with height, to find the speed that leaves vertical fine artifacts."
        }
    }
}

/// Desktop's Temp_Calibration_Dlg defaults for each kind of filament.
enum StudioCalibrationTemperatures {
    static let presets: [(name: String, start: Double, end: Double)] = [
        ("PLA", 230, 190), ("PETG", 250, 230), ("ABS / ASA", 270, 230), ("TPU", 240, 210), ("PA-CF / PET-CF", 320, 280),
    ]
}

/// The Calibration sheet: a test, its range, then a new project to slice and print.
struct StudioCalibrationTestsSheet: View {
    @ObservedObject var model: StudioModel
    var initial: StudioCalibrationTest = .temperature
    @Environment(\.dismiss) private var dismiss
    @State private var test: StudioCalibrationTest = .temperature
    @State private var start = 230.0
    @State private var end = 190.0
    @State private var step = 5.0
    /// Desktop's pressure advance methods.
    @State private var paMethod = "pa_tower"
    @State private var bowden = false
    @State private var confirming = false
    @State private var pendingPass = 1
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Group { sections }.studioFormRow()
            }
            .studioFormSheet()
            .navigationTitle("Calibration")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.buttonStyle(.studioQuiet)
                }
                .sharedBackgroundVisibility(.hidden)
                if test != .flowRate {
                    ToolbarItem(placement: .confirmationAction) {
                        // The sheet's one primary action.
                        Button("Create test") { create(pass: 1) }
                            .buttonStyle(StudioCapsuleButtonStyle(kind: .primary, height: 36))
                            .accessibilityIdentifier("calibration.create")
                    }
                    .sharedBackgroundVisibility(.hidden)
                }
            }
            .toolbarBackground(StudioColor.surface, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .alert("Replace the current project?", isPresented: $confirming) {
                Button("Replace", role: .destructive) { run(pass: pendingPass) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The test opens as a new project. Save your work first if you want to keep it.")
            }
            .onAppear { test = initial; defaults(for: initial) }
            .onChange(of: test) { _, next in defaults(for: next) }
        }
        // Neutral tint: green is only Create test.
        .tint(StudioColor.textPrimary)
    }

    @ViewBuilder private var sections: some View {
        Section {
            // Label left, value and chevron flush right; the menu keeps each test's icon.
            StudioMenuValueRow("Test", value: test.title, identifier: "calibration.test") {
                Picker("Test", selection: $test) {
                    ForEach(StudioCalibrationTest.allCases) { Label($0.title, systemImage: $0.symbol).tag($0) }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            Text(test.help).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        switch test {
        case .temperature:
            Section {
                ForEach(StudioCalibrationTemperatures.presets, id: \.name) { preset in
                    Button {
                        start = preset.start; end = preset.end
                    } label: {
                        HStack {
                            Text(preset.name).foregroundStyle(StudioColor.textPrimary)
                            Spacer()
                            Text("\(Int(preset.start)) → \(Int(preset.end)) °C").studioFont(.value)
                                .foregroundStyle(StudioColor.textValue)
                            // A chosen preset is a selection, not an action: a neutral check.
                            if start == preset.start && end == preset.end {
                                Image(systemName: "checkmark").foregroundStyle(StudioColor.textPrimary)
                            }
                        }
                    }
                    .accessibilityAddTraits(start == preset.start && end == preset.end ? .isSelected : [])
                }
            } header: {
                StudioFormHeader("Filament")
            }
            Section {
                number("Start (hottest)", value: $start, unit: "°C", identifier: "calibration.start")
                number("End (coolest)", value: $end, unit: "°C", identifier: "calibration.end")
            } header: {
                StudioFormHeader("Range")
            }
        case .flowRate:
            Section {
                Button("Pass 1: coarse, −20 % to +20 %") { create(pass: 1) }
                    .foregroundStyle(StudioColor.textPrimary)
                    .accessibilityIdentifier("calibration.flow.pass1")
                Button("Pass 2: fine, −9 % to 0 %") { create(pass: 2) }
                    .foregroundStyle(StudioColor.textPrimary)
                    .accessibilityIdentifier("calibration.flow.pass2")
            } header: {
                StudioFormHeader("Passes")
            }
        case .pressureAdvance:
            Section {
                // Segments: calibration.pa.method.pa_tower / pa_line / pa_pattern.
                StudioSegmented("Method", selection: $paMethod,
                                options: [(value: "pa_tower", label: "Tower"), (value: "pa_line", label: "Line"),
                                          (value: "pa_pattern", label: "Pattern")],
                                identifierPrefix: "calibration.pa.method")
                Toggle("Bowden extruder", isOn: $bowden)
                    .tint(StudioColor.accent)
                    .onChange(of: bowden) { _, on in start = 0; end = on ? 1 : 0.1; step = on ? 0.02 : 0.002 }
            } header: {
                StudioFormHeader("Method")
            }
            rangeSection(unit: "", digits: 3)
        case .retraction:
            rangeSection(unit: "mm")
        case .maxVolumetricSpeed:
            rangeSection(unit: "mm³/s")
        case .vfa:
            Section {
                number("Start speed", value: $start, unit: "mm/s", digits: 0, identifier: "calibration.start")
                number("End speed", value: $end, unit: "mm/s", digits: 0, identifier: "calibration.end")
                number("Step", value: $step, unit: "mm/s", digits: 0, identifier: "calibration.step")
            } header: {
                StudioFormHeader("Range")
            }
        }
        if let problem {
            Text(problem).studioFont(.footnote).foregroundStyle(StudioColor.dangerText)
                .accessibilityIdentifier("calibration.problem")
        }
        Section {
            Text("The test opens as a new project with the current printer and filament. Slice it and print it as usual.")
                .studioFont(.footnote).foregroundStyle(StudioColor.textTertiary)
        }
    }

    private func rangeSection(unit: String, digits: Int = 1) -> some View {
        Section {
            number("Start", value: $start, unit: unit, digits: digits, identifier: "calibration.start")
            number("End", value: $end, unit: unit, digits: digits, identifier: "calibration.end")
            number("Step", value: $step, unit: unit, digits: digits, identifier: "calibration.step")
        } header: {
            StudioFormHeader("Range")
        }
    }

    private func number(_ title: String, value: Binding<Double>, unit: String, digits: Int = 1, identifier: String) -> some View {
        HStack {
            Text(title).foregroundStyle(StudioColor.textPrimary)
            Spacer()
            TextField(title, value: value, format: .number.precision(.fractionLength(0...digits)))
                .studioFont(.value).foregroundStyle(StudioColor.textValue)
                .multilineTextAlignment(.trailing)
                .keyboardType(.decimalPad)
                .frame(maxWidth: 120)
                .accessibilityIdentifier(identifier)
            if !unit.isEmpty { Text(unit).studioFont(.value).foregroundStyle(StudioColor.textTertiary) }
        }
    }

    /// Desktop's dialog defaults.
    private func defaults(for test: StudioCalibrationTest) {
        problem = nil
        switch test {
        case .temperature: start = 230; end = 190; step = 5
        case .flowRate: break
        case .pressureAdvance: start = 0; end = bowden ? 1 : 0.1; step = bowden ? 0.02 : 0.002
        case .retraction: start = 0; end = 2; step = 0.1
        case .maxVolumetricSpeed: start = 5; end = 20; step = 0.5
        case .vfa: start = 40; end = 200; step = 20
        }
    }

    private func create(pass: Int) {
        pendingPass = pass
        if model.hasObjects { confirming = true } else { run(pass: pass) }
    }

    private func run(pass: Int) {
        let chosen = test
        Task {
            let mode = chosen == .pressureAdvance ? paMethod : chosen.mode
            if await model.startCalibration(chosen, mode: mode, start: start, end: end, step: step, pass: pass) {
                dismiss()
            } else {
                problem = model.error
            }
        }
    }
}
