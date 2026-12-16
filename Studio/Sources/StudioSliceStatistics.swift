import Foundation

/// Bambu Studio's sliced-plate statistics, as the desktop Preview legend
/// ("Slicing Result") shows them: per-filament use, flush and prime-tower
/// amounts, cost, normal / silent time estimates and per-line-type times.
///
/// Decoded from the slice report's "statistics" object written by
/// core/SliceStatistics.hpp. The engine computes every number with the
/// desktop's formulas; the formatters below reproduce the desktop's printf
/// formats and `short_time(get_time_dhms(t))`, so the iPad prints the same text.
/// Reports from older engines have no statistics: `init?(json:)` returns nil
/// and the Preview falls back to its basic summary.
struct StudioSliceStatistics: Equatable, Sendable {
    /// Filament length (metres) and weight (grams).
    struct Usage: Equatable, Sendable {
        var meters: Double
        var grams: Double
        static let zero = Usage(meters: 0, grams: 0)
        /// The legend's "%.2f m".
        var lengthText: String { StudioSliceStatistics.lengthText(meters) }
        /// The legend's "%.2f g".
        var weightText: String { StudioSliceStatistics.weightText(grams) }
    }

    /// One used filament (the desktop "Filament" table row).
    struct Filament: Equatable, Sendable, Identifiable {
        /// 1-based filament number, as the legend shows it.
        let index: Int
        /// The configured filament colour ("#RRGGBB"), possibly empty.
        let colour: String
        /// The configured filament type ("PLA", "PETG", ...), possibly empty.
        let type: String
        let model: Usage
        let support: Usage
        let flushed: Usage
        let tower: Usage
        /// The row's Total column (model + support + flushed + tower).
        let total: Usage
        /// total weight × filament_cost (per kg), as PrintStatistics.
        let cost: Double
        var id: Int { index }
        /// 0-based material slot.
        var slot: Int { index - 1 }
    }

    /// The desktop's displayed-column mask: a column appears when any used
    /// filament has an amount in it.
    struct Columns: Equatable, Sendable {
        var model = false
        var support = false
        var flushed = false
        var tower = false
        /// The legend adds a Total column only next to a non-Model column.
        var showsTotal: Bool { support || flushed || tower }
    }

    struct Totals: Equatable, Sendable {
        /// PrintStatistics total ("Total:" in Summary, "Total Filament").
        let used: Usage
        /// PrintStatistics total cost ("Cost:").
        let cost: Double
        // The legend's Total row, per column.
        let model: Usage
        let support: Usage
        let flushed: Usage
        let tower: Usage
        /// The legend's Total row, Total column.
        let table: Usage
        /// "Model Filament": total − support − flushed − tower.
        let modelFilament: Usage
    }

    enum TimeMode: String, CaseIterable, Identifiable, Sendable {
        case normal, silent
        var id: String { rawValue }
        var title: String { self == .normal ? "Normal mode" : "Silent mode" }
    }

    /// One time-estimator mode ("Total Estimation" block).
    struct Estimate: Equatable, Sendable {
        let total: Float
        let prepare: Float
        /// "Model printing time" = total − prepare − timelapse.
        let modelPrinting: Float
    }

    struct Times: Equatable, Sendable {
        let normal: Estimate
        /// Present only when the engine estimated a silent mode.
        let silent: Estimate?
        /// Traditional-timelapse time (shown as "Prepare and timelapse time").
        let timelapse: Float
    }

    /// One line type ("Line Type" table row).
    struct Role: Equatable, Sendable, Identifiable {
        /// ExtrusionRole value (1 Inner wall, 2 Outer wall, ... 20 Flush).
        let role: Int
        /// Bambu's English role name.
        let name: String
        let seconds: Float
        let silentSeconds: Float?
        let used: Usage
        var id: Int { role }
    }

    struct Travel: Equatable, Sendable {
        let seconds: Float
        let silentSeconds: Float?
    }

    /// One column of a filament (or Total) row: "Model", "Support",
    /// "Flushed" or "Tower".
    struct Line: Equatable, Sendable, Identifiable {
        let title: String
        let usage: Usage
        var id: String { title }
    }

    let filaments: [Filament]
    let columns: Columns
    let totals: Totals
    /// Distinguish an explicitly reported zero cost from absent metadata.
    let reportedCost: Double?
    let times: Times
    let roles: [Role]
    let travel: Travel
    /// "Filament change times".
    let filamentChanges: Int
    let flushFilamentChanges: Int
    /// Per-layer print time, normal mode; layer 1 without the start G-code,
    /// as the engine hands it to the desktop preview.
    let layerTimes: [Float]
    /// The fastest and slowest layer exactly as the desktop's Layer Time
    /// legend range (the engine's finalized per-move layer durations); nil
    /// when the engine did not provide it, and the row is then not shown.
    let layerTimeRange: ClosedRange<Float>?
}

// MARK: - Decoding

extension StudioSliceStatistics {
    /// Decodes the report's "statistics" object; nil for older reports (no
    /// object, an empty object or an unknown shape).
    init?(json data: Data?) {
        guard let data, !data.isEmpty else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let raw = try? decoder.decode(Raw.self, from: data),
              let version = raw.schemaVersion, version >= 1 else { return nil }
        self.init(raw)
    }

    private init(_ raw: Raw) {
        func usage(_ meters: Double?, _ grams: Double?) -> Usage {
            Usage(meters: Self.finite(meters), grams: Self.finite(grams))
        }
        func seconds(_ value: Double?) -> Float { Float(Self.finite(value)) }
        func optionalSeconds(_ value: Double?) -> Float? { value.flatMap { $0.isFinite ? Float($0) : nil } }

        filaments = (raw.filaments ?? []).compactMap { row in
            guard let index = row.index, index >= 1 else { return nil }
            return Filament(index: index, colour: row.colour ?? "", type: row.type ?? "",
                            model: usage(row.modelM, row.modelG), support: usage(row.supportM, row.supportG),
                            flushed: usage(row.flushedM, row.flushedG), tower: usage(row.towerM, row.towerG),
                            total: usage(row.totalM, row.totalG), cost: Self.finite(row.cost))
        }
        columns = Columns(model: raw.columns?.model ?? false, support: raw.columns?.support ?? false,
                          flushed: raw.columns?.flushed ?? false, tower: raw.columns?.tower ?? false)
        let totals = raw.totals
        reportedCost = totals?.cost.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        self.totals = Totals(used: usage(totals?.totalM, totals?.totalG), cost: Self.finite(totals?.cost),
                             model: usage(totals?.modelM, totals?.modelG), support: usage(totals?.supportM, totals?.supportG),
                             flushed: usage(totals?.flushedM, totals?.flushedG), tower: usage(totals?.towerM, totals?.towerG),
                             table: usage(totals?.tableTotalM, totals?.tableTotalG),
                             modelFilament: usage(totals?.modelFilamentM, totals?.modelFilamentG))

        let time = raw.times
        let timelapse = seconds(time?.timelapseS)
        func estimate(total: Double?, prepare: Double?, model: Double?) -> Estimate {
            let total = seconds(total), prepare = seconds(prepare)
            let fallback = Float(Double(total - prepare) - Double(timelapse))
            return Estimate(total: total, prepare: prepare, modelPrinting: optionalSeconds(model) ?? fallback)
        }
        let silent: Estimate?
        if let silentTotal = optionalSeconds(time?.silentS), silentTotal > 0 {
            silent = estimate(total: time?.silentS, prepare: time?.silentPrepareS, model: time?.silentModelS)
        } else {
            silent = nil
        }
        times = Times(normal: estimate(total: time?.normalS, prepare: time?.prepareS, model: time?.modelS),
                      silent: silent, timelapse: timelapse)

        roles = (raw.roles ?? []).compactMap { row in
            guard let role = row.role, role >= 0 else { return nil }
            return Role(role: role, name: row.name ?? "", seconds: seconds(row.seconds),
                        silentSeconds: silent == nil ? nil : optionalSeconds(row.silentSeconds),
                        used: usage(row.usedM, row.usedG))
        }
        travel = Travel(seconds: seconds(raw.travel?.seconds),
                        silentSeconds: silent == nil ? nil : optionalSeconds(raw.travel?.silentSeconds))
        filamentChanges = max(0, raw.filamentChanges ?? 0)
        flushFilamentChanges = max(0, raw.flushFilamentChanges ?? 0)
        layerTimes = (raw.layerTimesS ?? []).map { seconds($0) }
        if let range = raw.layerTimeRangeS, range.count == 2,
           let low = optionalSeconds(range[0]), let high = optionalSeconds(range[1]), low > 0, low <= high {
            layerTimeRange = low...high
        } else {
            layerTimeRange = nil
        }
    }

    private static func finite(_ value: Double?) -> Double {
        guard let value, value.isFinite else { return 0 }
        return value
    }

    /// The JSON as written by core/SliceStatistics.hpp (snake_case keys).
    /// Every field is optional so a partial object still decodes.
    private struct Raw: Decodable {
        struct Filament: Decodable {
            var index: Int?
            var colour: String?
            var type: String?
            var modelM: Double?
            var modelG: Double?
            var supportM: Double?
            var supportG: Double?
            var flushedM: Double?
            var flushedG: Double?
            var towerM: Double?
            var towerG: Double?
            var totalM: Double?
            var totalG: Double?
            var cost: Double?
        }
        struct Columns: Decodable {
            var model: Bool?
            var support: Bool?
            var flushed: Bool?
            var tower: Bool?
        }
        struct Totals: Decodable {
            var totalM: Double?
            var totalG: Double?
            var cost: Double?
            var modelM: Double?
            var modelG: Double?
            var supportM: Double?
            var supportG: Double?
            var flushedM: Double?
            var flushedG: Double?
            var towerM: Double?
            var towerG: Double?
            var tableTotalM: Double?
            var tableTotalG: Double?
            var modelFilamentM: Double?
            var modelFilamentG: Double?
        }
        struct Times: Decodable {
            var normalS: Double?
            var prepareS: Double?
            var timelapseS: Double?
            var modelS: Double?
            var silentS: Double?
            var silentPrepareS: Double?
            var silentModelS: Double?
        }
        struct Role: Decodable {
            var role: Int?
            var name: String?
            var seconds: Double?
            var usedM: Double?
            var usedG: Double?
            var silentSeconds: Double?
        }
        struct Travel: Decodable {
            var seconds: Double?
            var silentSeconds: Double?
        }
        var schemaVersion: Int?
        var filaments: [Filament]?
        var columns: Columns?
        var totals: Totals?
        var times: Times?
        var roles: [Role]?
        var travel: Travel?
        var filamentChanges: Int?
        var flushFilamentChanges: Int?
        var layerTimesS: [Double?]?
        var layerTimeRangeS: [Double?]?
    }
}

extension SliceSummary {
    /// The typed statistics of this slice, or nil for an older report.
    var statistics: StudioSliceStatistics? { StudioSliceStatistics(json: statisticsJSON) }
}

// MARK: - Presentation (desktop wording and formats)

extension StudioSliceStatistics {
    func estimate(_ mode: TimeMode) -> Estimate {
        mode == .silent ? (times.silent ?? times.normal) : times.normal
    }

    /// One layer's print time (normal mode, 0-based layer) for the Preview
    /// move slider; nil when the engine gave none, so nothing is invented.
    func layerTime(at layer: Int) -> Float? {
        guard layerTimes.indices.contains(layer) else { return nil }
        let seconds = layerTimes[layer]
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    /// The desktop offers "Switch to silent mode" only when a silent estimate
    /// exists and rounds to a different time than normal mode.
    var offersSilentMode: Bool {
        guard let silent = times.silent, silent.total > 0, times.normal.total > 0 else { return false }
        return Self.shortTime(silent.total) != Self.shortTime(times.normal.total)
    }

    /// "Total Estimation" (Line Type) / "Time Estimation" (other schemes),
    /// with the mode suffix when two different modes exist.
    func estimationTitle(lineType: Bool, mode: TimeMode) -> String {
        let title = lineType ? "Total Estimation" : "Time Estimation"
        return offersSilentMode ? title + " [\(mode.title)]" : title
    }

    /// "Prepare time", or "Prepare and timelapse time" with timelapse G-code.
    var prepareTitle: String { times.timelapse != 0 ? "Prepare and timelapse time" : "Prepare time" }

    /// The prepare row is shown only when the prepare time is non-zero.
    func prepareText(_ mode: TimeMode) -> String? {
        let prepare = estimate(mode).prepare
        guard prepare != 0 else { return nil }
        let text = Self.shortTime(prepare)
        return times.timelapse != 0 ? text + " + " + Self.shortTime(times.timelapse) : text
    }

    func seconds(of role: Role, mode: TimeMode) -> Float {
        mode == .silent ? (role.silentSeconds ?? role.seconds) : role.seconds
    }

    /// The Line Type "Time" cell: blank when the role took no time.
    func timeText(of role: Role, mode: TimeMode) -> String {
        let value = seconds(of: role, mode: mode)
        return value > 0 ? Self.shortTime(value) : ""
    }

    func percentText(of role: Role, mode: TimeMode) -> String {
        Self.percentText(seconds(of: role, mode: mode), of: estimate(mode).total)
    }

    func travelSeconds(_ mode: TimeMode) -> Float {
        mode == .silent ? (travel.silentSeconds ?? travel.seconds) : travel.seconds
    }

    func travelTimeText(_ mode: TimeMode) -> String {
        let value = travelSeconds(mode)
        return value > 0 ? Self.shortTime(value) : ""
    }

    func travelPercentText(_ mode: TimeMode) -> String {
        Self.percentText(travelSeconds(mode), of: estimate(mode).total)
    }

    /// A filament row's headline amount: the Total column, or the Model
    /// column when it is the only one (the desktop's single-column layout).
    func headline(_ filament: Filament) -> Usage { columns.showsTotal ? filament.total : filament.model }

    /// The Total row's headline amount.
    var totalHeadline: Usage { columns.showsTotal ? totals.table : totals.model }

    /// The displayed columns of one filament (or of the Total row when nil),
    /// in the desktop's order Model, Support, Flushed, Tower. Empty when the
    /// Model column is the only one, as the headline already shows it.
    func breakdown(_ filament: Filament?) -> [Line] {
        guard columns.showsTotal else { return [] }
        var rows: [Line] = []
        if columns.model { rows.append(Line(title: "Model", usage: filament?.model ?? totals.model)) }
        if columns.support { rows.append(Line(title: "Support", usage: filament?.support ?? totals.support)) }
        if columns.flushed { rows.append(Line(title: "Flushed", usage: filament?.flushed ?? totals.flushed)) }
        if columns.tower { rows.append(Line(title: "Tower", usage: filament?.tower ?? totals.tower)) }
        return rows
    }

    /// Used slots include extrusion evidence and non-zero report usage. Empty configured
    /// slots never make a complete estimate look as though a price is missing.
    static func usedSlots(statistics: StudioSliceStatistics?, tools: [Int]) -> [Int] {
        let reported = statistics?.filaments.filter {
            [$0.total, $0.model, $0.support, $0.flushed, $0.tower].contains { $0.grams > 0 || $0.meters > 0 }
        }.map(\.slot) ?? []
        return Set(tools.filter { $0 >= 0 } + reported).sorted()
    }

    static func missingPriceSlots(statistics: StudioSliceStatistics?, tools: [Int], serializedPrices: String?, canEditPrices: Bool = true) -> [Int] {
        guard canEditPrices else { return [] }
        let prices = (serializedPrices ?? "").split(separator: ",", omittingEmptySubsequences: false)
            .map { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return usedSlots(statistics: statistics, tools: tools).filter { slot in
            guard prices.indices.contains(slot), let price = prices[slot], price.isFinite, price > 0 else { return true }
            return false
        }
    }

    /// The total uses the slice's existing price unit; no currency conversion.
    static func approximateCostText(_ cost: Double?, missingPriceSlots: [Int]) -> String {
        guard missingPriceSlots.isEmpty else { return "Add price" }
        guard let cost, cost.isFinite, cost >= 0 else { return "—" }
        return "≈" + costText(cost)
    }

    // MARK: Desktop formats

    /// Only measured intervals on extrusion moves. Hide absent estimates.
    static func extrusionTimeText(_ seconds: Float?) -> String? {
        guard let seconds, seconds.isFinite, seconds > 0, seconds < 2_000_000_000 else { return nil }
        return "Extrusion ≈" + shortTime(seconds)
    }

    /// The legend's "%.2f m".
    static func lengthText(_ meters: Double) -> String { String(format: "%.2f m", meters) }
    /// The legend's "%.2f g".
    static func weightText(_ grams: Double) -> String { String(format: "%.2f g", grams) }
    /// The legend's "%.2f" cost.
    static func costText(_ cost: Double) -> String { String(format: "%.2f", cost) }
    /// The Summary scheme's "Total:" value, "%.2f m / %.2f g".
    static func summaryText(_ usage: Usage) -> String { String(format: "%.2f m / %.2f g", usage.meters, usage.grams) }

    /// The Line Type "Percent" cell: "0%" without time, "<0.1%" up to 0.1 %,
    /// else "%.1f%%" of the mode time (float arithmetic, as the desktop).
    static func percentText(_ seconds: Float, of total: Float) -> String {
        let fraction: Float = seconds > 0 && total > 0 ? seconds / total : 0
        guard fraction.isFinite, fraction != 0 else { return "0%" }
        // The desktop compares the float fraction with the double 0.001.
        return Double(fraction) > 0.001 ? String(format: "%.1f%%", Double(fraction * 100)) : "<0.1%"
    }

    /// Bambu's `short_time(get_time_dhms(seconds))` (libslic3r/Utils.hpp):
    /// "%dd%dh%dm" / "%dh%dm" (seconds ≥ 30 round the minute up),
    /// "%dm%ds", "%ds", "<1s" or "0s", with the same float arithmetic.
    static func shortTime(_ seconds: Float) -> String {
        guard seconds.isFinite, abs(seconds) < 2_000_000_000 else { return "0s" }
        // get_time_dhms
        var time = seconds
        let days = Int(time / 86400)
        time -= Float(days) * 86400
        let hours = Int(time / 3600)
        time -= Float(hours) * 3600
        let minutes = Int(time / 60)
        time -= Float(minutes) * 60

        // short_time: parse the dhms text, round, format.
        if days > 0 || hours > 0 {
            var (d, h, m) = (days > 0 ? days : 0, hours, minutes)
            if d + h > 0 && Int(time) >= 30 {
                m += 1
                if m == 60 {
                    m = 0
                    h += 1
                    if h == 24 { h = 0; d += 1 }
                }
            }
            return d > 0 ? "\(d)d\(h)h\(m)m" : "\(h)h\(m)m"
        }
        if minutes > 0 { return "\(minutes)m\(Int(time))s" }
        if time > 1 { return "\(Int(time))s" }
        // "%fs" printed with six decimals, then read back as a float.
        let parsed = Float(String(format: "%f", Double(time))) ?? 0
        let whole = Int(parsed)
        if whole >= 1 { return "\(whole)s" }
        if parsed > 0 && parsed < 1 { return "<1s" }
        if whole == 0 { return "0s" }
        return ""
    }
}

// MARK: - Shared presentation formats

/// Display only: never rewrites project names or stored coordinates.
enum StudioDisplayFormat {
    static func number(_ value: Double, digits: ClosedRange<Int> = 0...2,
                       locale: Locale = .current) -> String {
        guard value.isFinite else { return "—" }
        let roundedZero = abs(value) < 0.5 / pow(10, Double(digits.upperBound))
        return (roundedZero ? 0 : value).formatted(
            .number.locale(locale).grouping(.never).precision(.fractionLength(digits)))
    }

    static func unitSuffix(_ unit: String) -> String {
        unit.isEmpty || unit == "°" || unit == "%" ? unit : " " + unit
    }

    static func value(_ value: Double, unit: String, digits: ClosedRange<Int> = 0...2,
                      locale: Locale = .current) -> String {
        guard value.isFinite else { return "—" }
        return number(value, digits: digits, locale: locale) + unitSuffix(unit)
    }

    static func objectTitle(_ name: String) -> String {
        guard !name.isEmpty else { return "Untitled object" }
        // Split objects keep the file's extension plus a counter
        // ("Cube.stl_2"): show "Cube 2", so the parts still differ.
        var stem = name, counter = ""
        if let underscore = name.lastIndex(of: "_") {
            let digits = name[name.index(after: underscore)...]
            if !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
                stem = String(name[..<underscore]); counter = " " + String(digits)
            }
        }
        // A renamed "Bracket v1.2" keeps its name.
        let extensions = ["gcode.3mf", "3mf", "stl", "obj", "amf", "step", "stp",
                          "gltf", "glb", "fbx", "usd", "usda", "usdc", "usdz", "abc", "ply", "svg"]
        for ext in extensions where stem.lowercased().hasSuffix("." + ext) {
            let title = String(stem.dropLast(ext.count + 1))
            if !title.isEmpty { return title + counter }
        }
        return name
    }

    /// Read-only coordinates. Preserve every entry, its order and precision;
    /// equal offsets may belong to different nozzles and must not collapse.
    static func pointSummary(_ raw: String, type: String) -> String? {
        guard ["point", "points", "point3"].contains(type),
              let rows = StudioStructuredSetting.rows(raw, type: type), !rows.isEmpty,
              rows.allSatisfy({ $0.allSatisfy { Double($0)?.isFinite == true } }) else { return nil }
        return rows.enumerated().map { index, coordinates in
            let axes = zip(["X", "Y", "Z"], coordinates).map { "\($0) \($1)" }.joined(separator: " · ")
            return rows.count > 1 ? "Point \(index + 1): " + axes : axes
        }.joined(separator: "\n")
    }

    /// Rectangles show dimensions; other outlines explicitly say Bounds.
    /// Raw coordinates remain available in the existing editor/details.
    static func areaSummary(_ raw: String, locale: Locale = .current) -> String? {
        if raw.contains("#") {
            let areas = raw.split(separator: "#", omittingEmptySubsequences: false)
            let summaries = areas.compactMap { areaSummary(String($0), locale: locale) }
            guard summaries.count == areas.count else { return nil }
            return summaries.enumerated().map { "Area \($0.offset + 1): " + $0.element }.joined(separator: "\n")
        }
        var points: [SIMD2<Double>] = []
        for pair in raw.split(separator: ",", omittingEmptySubsequences: false) {
            let values = pair.split(separator: "x", omittingEmptySubsequences: false)
            guard values.count == 2,
                  let x = Double(values[0].trimmingCharacters(in: .whitespacesAndNewlines)),
                  let y = Double(values[1].trimmingCharacters(in: .whitespacesAndNewlines)),
                  x.isFinite, y.isFinite else { return nil }
            points.append(SIMD2(x, y))
        }
        if points.count > 3, points.first == points.last { points.removeLast() }
        guard points.count >= 3,
              let minX = points.map(\.x).min(), let maxX = points.map(\.x).max(),
              let minY = points.map(\.y).min(), let maxY = points.map(\.y).max() else { return nil }
        let width = maxX - minX, height = maxY - minY
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let corners = Set([SIMD2(minX, minY), SIMD2(maxX, minY), SIMD2(maxX, maxY), SIMD2(minX, maxY)])
        var twiceArea = 0.0
        for index in points.indices {
            let a = points[index] - SIMD2(minX, minY)
            let b = points[(index + 1) % points.count] - SIMD2(minX, minY)
            twiceArea += a.x * b.y - b.x * a.y
        }
        let rectangle = points.count == 4 && Set(points) == corners &&
            abs(abs(twiceArea) - 2 * width * height) <= max(1e-8, width * height * 1e-10)
        let dimensions = number(width, locale: locale) + " × " + number(height, locale: locale) + " mm"
        return rectangle ? dimensions : "Bounds: " + dimensions
    }
}
