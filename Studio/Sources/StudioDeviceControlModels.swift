import Foundation

/// Presentation drafts only. The Store remains the sole owner of command UUIDs,
/// durable attempts, submission, reconciliation and reported outcomes.
/// Snapshots must be projected by the Store from trusted, originally timestamped
/// observations. A fresh unrelated delta must not restamp retained control fields.
enum StudioDeviceControlModels {
    enum Issue: Error, Equatable {
        case invalidBinding, changedContext, staleObservation, missingEvidence
        case unavailable, busy, unresolvedRequest, invalidEdit, invalidState
        case notIdle, upgrading, homingRequired, confirmationRequired, contentsReviewRequired
    }
    enum Phase: Equatable { case editing, reviewing, consumed, dismissed }
    enum Readiness: Equatable {
        case ready, busy, unresolvedRequest, unavailable
        func requireReady() throws {
            switch self {
            case .ready: return
            case .busy: throw Issue.busy
            case .unresolvedRequest: throw Issue.unresolvedRequest
            case .unavailable: throw Issue.unavailable
            }
        }
    }

    struct PrinterBinding: Equatable, Sendable {
        let configuration: StudioControllerConfiguration
        let controllerID: UUID
        let sessionID: UUID
        let printerID: String
        let serialSHA256: String
        /// Store transport/selection lifetime; changing a target retires review.
        let selectionGeneration: UUID

        fileprivate func validate() throws {
            guard !printerID.isEmpty, printerID.utf8.count <= 128,
                  !printerID.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  serialSHA256.utf8.count == 64,
                  serialSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw Issue.invalidBinding
            }
        }
    }

    struct Observation: Equatable, Sendable {
        let binding: PrinterBinding
        /// Locally observed source revision, not an invented printer command ID.
        let revision: UInt64
        let capturedUptime: TimeInterval
        func validate(now: TimeInterval, against reviewed: Self? = nil) throws {
            try binding.validate()
            guard now.isFinite, capturedUptime.isFinite, capturedUptime >= 0,
                  now >= capturedUptime, now - capturedUptime <= 15 else { throw Issue.staleObservation }
            if let reviewed {
                guard binding == reviewed.binding, revision >= reviewed.revision,
                      capturedUptime >= reviewed.capturedUptime else { throw Issue.changedContext }
            }
        }
    }

    enum Axis: String, CaseIterable, Equatable, Sendable { case x, y, z
        fileprivate var homeBit: Int { switch self { case .x: return 1; case .y: return 2; case .z: return 4 } }
    }
    enum Motion: Equatable, Sendable {
        case jog(axis: Axis, millimeters: Int)
        case home
        var intent: StudioControllerIntent {
            switch self {
            case .jog(let axis, let millimeters): return .jog(axis: axis.rawValue, distance: millimeters)
            case .home: return .home
            }
        }
    }
    struct MotionSourceIdentity: Equatable, Sendable {
        let adapterSessionID: UUID
        let providerID: UUID
        let selectionGeneration: UInt64
    }
    struct MotionSnapshot: Equatable, Sendable {
        let observation: Observation
        let hardwareGeneration: UInt64
        let idle: Bool?
        let upgrading: Bool?
        /// Normalized axis mask, not raw home_flag. High raw bits carry other
        /// flags; only a trusted fresh report projector may normalize them.
        let homeFlags: Int?
        /// Actual qualified controller capabilities, never inferred from model.
        let jogAvailable: Bool
        let homeAvailable: Bool
        var sourceIdentity: MotionSourceIdentity? = nil
        var qualifiedJogActions: Set<String>? = nil
        /// Genuine controller observation UUID, distinct from a local reviewID.
        var sourceSnapshotID: UUID? = nil

        /// DevAxis.h masks the low three bits of a UInt32 home_flag. We do not
        /// adopt the desktop legacy raw-zero=>homed fallback. No receipt is
        /// created here: calling this on a retained value cannot make it fresh.
        static func normalizedHomeFlags(_ raw: StudioControllerValue?) -> Int? {
            guard case .integer(let value)? = raw, value > 0, value <= Int64(UInt32.max) else { return nil }
            return Int(value & 7)
        }

        fileprivate func validate(_ action: Motion, now: TimeInterval, against reviewed: Self? = nil) throws {
            try observation.validate(now: now, against: reviewed?.observation)
            guard (sourceIdentity == nil) == (sourceSnapshotID == nil) else { throw Issue.missingEvidence }
            if let sourceIdentity, let sourceSnapshotID {
                let reference = StudioControllerMotionReviewReference(providerID: sourceIdentity.providerID,
                    adapterSessionID: sourceIdentity.adapterSessionID, selectionGeneration: sourceIdentity.selectionGeneration,
                    hardwareGeneration: hardwareGeneration, snapshotID: sourceSnapshotID)
                guard reference.isValid else { throw Issue.missingEvidence }
            }
            if let reviewed {
                guard sourceIdentity == reviewed.sourceIdentity,
                      hardwareGeneration == reviewed.hardwareGeneration, idle == reviewed.idle,
                      upgrading == reviewed.upgrading, homeFlags == reviewed.homeFlags else { throw Issue.changedContext }
            }
            guard let idle, let upgrading else { throw Issue.missingEvidence }
            guard idle else { throw Issue.notIdle }
            guard !upgrading else { throw Issue.upgrading }
            switch action {
            case .home: guard homeAvailable else { throw Issue.unavailable }
            case .jog(let axis, let amount):
                guard jogAvailable else { throw Issue.unavailable }
                guard [-10, -1, 1, 10].contains(amount) else { throw Issue.invalidEdit }
                if let qualifiedJogActions {
                    let action = axis.rawValue + (amount < 0 ? "Minus" : "Plus") + String(abs(amount))
                    guard qualifiedJogActions.contains(action) else { throw Issue.unavailable }
                }
                guard let homeFlags, (0...7).contains(homeFlags), homeFlags & axis.homeBit == axis.homeBit else {
                    throw Issue.homingRequired
                }
            }
        }
    }

    enum DryingKind: Int, Equatable, Sendable {
        case ams2Pro = 3, amsHT = 4
        var temperatureRange: ClosedRange<Int> { self == .ams2Pro ? 45...65 : 45...85 }
        var unitIDs: ClosedRange<Int> { self == .ams2Pro ? 0...3 : 128...152 }
    }
    struct DryingUnit: Equatable, Sendable {
        let id: Int
        let kind: DryingKind
        /// Local tracker advances on removal/replacement/rebinding; ID is reusable.
        let identityGeneration: UInt64
        init(id: Int, kind: DryingKind, identityGeneration: UInt64) throws {
            guard kind.unitIDs.contains(id) else { throw Issue.invalidBinding }
            self.id = id; self.kind = kind; self.identityGeneration = identityGeneration
        }
        init(reported unit: StudioPrinterAMS, identityGeneration: UInt64) throws {
            guard unit.isPresent == true, let raw = unit.id, let id = Int(raw), String(id) == raw,
                  let code = unit.typeCode, let kind = DryingKind(rawValue: code) else { throw Issue.missingEvidence }
            try self.init(id: id, kind: kind, identityGeneration: identityGeneration)
        }
    }
    enum DryingState: Int, Equatable, Sendable {
        case off = 0, checking = 1, drying = 2, cooling = 3, stopping = 4
        case error = 5, heaterOutOfControl = 6, factoryTesting = 7

        var allowsStart: Bool { self == .off || self == .cooling }
        // Keep Stop available for a heater fault even if the timer has expired.
        var allowsStop: Bool { self == .drying || self == .error || self == .heaterOutOfControl }
    }
    struct DryingSettings: Equatable, Sendable {
        let temperatureC: Int
        let hours: Int
        func validate(for kind: DryingKind) throws {
            guard kind.temperatureRange.contains(temperatureC), (1...24).contains(hours) else { throw Issue.invalidEdit }
        }
        static func parse(temperature: String, hours: String) throws -> Self {
            func integer(_ text: String) throws -> Int {
                guard !text.isEmpty, text.utf8.count <= 3, text.utf8.allSatisfy({ (48...57).contains($0) }),
                      let value = Int(text) else { throw Issue.invalidEdit }
                return value
            }
            return try .init(temperatureC: integer(temperature), hours: integer(hours))
        }
    }
    struct DryingSnapshot: Equatable, Sendable {
        let observation: Observation
        let unit: DryingUnit
        let present: Bool?
        let remoteDrying: Bool?
        let state: DryingState?
        let upgrading: Bool?
        let startAvailable: Bool
        let stopAvailable: Bool
        /// Store-owned qualification of full AMSDrying material/preset/firmware
        /// evidence. Nil MUST remain unavailable; a merged StudioPrinterSnapshot
        /// alone does not qualify Start. Advance when relevant choices change.
        let startSafetyGeneration: UUID?
        /// Exact settings checked by the material/firmware reviewer. An edit
        /// must obtain new qualification, never reuse a cooler setting's proof.
        let qualifiedStartSettings: DryingSettings?
        let reportedSettings: DryingSettings?

        fileprivate func validate(start: Bool, now: TimeInterval, against reviewed: Self? = nil) throws {
            try observation.validate(now: now, against: reviewed?.observation)
            if let reviewed {
                guard unit == reviewed.unit, present == reviewed.present, remoteDrying == reviewed.remoteDrying,
                      state == reviewed.state, upgrading == reviewed.upgrading,
                      !start || (startSafetyGeneration == reviewed.startSafetyGeneration &&
                                 qualifiedStartSettings == reviewed.qualifiedStartSettings) else { throw Issue.changedContext }
            }
            guard let present, let remoteDrying, let state, let upgrading else { throw Issue.missingEvidence }
            guard present, remoteDrying else { throw Issue.unavailable }
            guard !upgrading else { throw Issue.upgrading }
            if start {
                guard startAvailable else { throw Issue.unavailable }
                guard startSafetyGeneration != nil else { throw Issue.missingEvidence }
                guard state.allowsStart else { throw Issue.invalidState }
            } else {
                guard stopAvailable else { throw Issue.unavailable }
                guard state.allowsStop else { throw Issue.invalidState }
            }
        }
    }

    /// Immutable presentation choice. Not a transport permission or an API request.
    /// Store must refresh and revalidate this exact binding before its existing
    /// private submit path; plain send(intent) can otherwise retarget after await.
    struct ReviewedAction: Sendable {
        /// Ephemeral review identity, never the durable command/request UUID.
        /// Store consumes it before awaiting refresh, including across value copies.
        let reviewID = UUID()
        let intent: StudioControllerIntent
        let binding: PrinterBinding
        fileprivate let motion: MotionSnapshot?
        fileprivate let drying: DryingSnapshot?

        /// Uses only the immutable display-time context. A fresh GET may carry
        /// another snapshot UUID, but must never replace this reviewed reference.
        var motionReview: StudioControllerMotionReviewReference? {
            guard let motion, let source = motion.sourceIdentity, let snapshotID = motion.sourceSnapshotID else { return nil }
            return .init(providerID: source.providerID, adapterSessionID: source.adapterSessionID,
                         selectionGeneration: source.selectionGeneration, hardwareGeneration: motion.hardwareGeneration,
                         snapshotID: snapshotID)
        }

        func validate(latest: MotionSnapshot, readiness: Readiness, now: TimeInterval) throws {
            try readiness.requireReady()
            guard let motion else { throw Issue.changedContext }
            // A later matching report must not extend this frozen review's life.
            // The Store may prune consumed review IDs after this hard ceiling.
            try motion.observation.validate(now: now)
            let action: Motion
            switch intent {
            case .home: action = .home
            case .jog(let axis, let distance):
                guard let axis = Axis(rawValue: axis) else { throw Issue.invalidEdit }
                action = .jog(axis: axis, millimeters: distance)
            default: throw Issue.changedContext
            }
            try latest.validate(action, now: now, against: motion)
        }
        func validate(latest: DryingSnapshot, readiness: Readiness, now: TimeInterval) throws {
            try readiness.requireReady()
            guard let drying else { throw Issue.changedContext }
            try drying.observation.validate(now: now)
            let start: Bool
            switch intent {
            case .dryStart(let id, let temperature, let minutes):
                guard id == String(drying.unit.id), minutes % 60 == 0 else { throw Issue.changedContext }
                let settings = DryingSettings(temperatureC: temperature, hours: minutes / 60)
                try settings.validate(for: drying.unit.kind)
                guard latest.qualifiedStartSettings == settings else { throw Issue.changedContext }
                start = true
            case .dryStop(let id):
                guard id == String(drying.unit.id) else { throw Issue.changedContext }; start = false
            default: throw Issue.changedContext
            }
            try latest.validate(start: start, now: now, against: drying)
        }
    }

    struct MotionEditor {
        let expectedBinding: PrinterBinding
        private(set) var phase = Phase.editing
        private(set) var choice: Motion?
        private(set) var review: ReviewedAction?
        init(binding: PrinterBinding) { expectedBinding = binding }
        mutating func select(_ choice: Motion) throws {
            guard phase == .editing else { throw Issue.invalidState }
            _ = try choice.intent.parameters()
            self.choice = choice
        }
        mutating func review(latest: MotionSnapshot, readiness: Readiness, now: TimeInterval) throws {
            guard phase == .editing, let choice else { throw Issue.invalidState }
            try readiness.requireReady()
            guard latest.observation.binding == expectedBinding else { throw Issue.changedContext }
            try latest.validate(choice, now: now)
            review = .init(intent: choice.intent, binding: expectedBinding, motion: latest, drying: nil)
            phase = .reviewing
        }
        mutating func consume(latest: MotionSnapshot, readiness: Readiness, now: TimeInterval, confirmed: Bool) throws -> ReviewedAction {
            guard phase == .reviewing, let review else { throw Issue.invalidState }
            guard confirmed else { throw Issue.confirmationRequired }
            try review.validate(latest: latest, readiness: readiness, now: now)
            phase = .consumed // Synchronous one-use UI gate; Store owns request state.
            return review
        }
        mutating func edit() throws {
            guard phase == .reviewing else { throw Issue.invalidState }; review = nil; phase = .editing
        }
        mutating func dismiss() {
            guard phase != .consumed else { return }
            review = nil; choice = nil; phase = .dismissed
        }
    }

    struct DryingEditor {
        let expectedBinding: PrinterBinding
        let unit: DryingUnit
        let initialDraft: DryingSettings
        /// Retained display evidence only. Editing never overwrites reported values.
        let reportedSettings: DryingSettings?
        private(set) var draft: DryingSettings
        private(set) var phase = Phase.editing
        private(set) var review: ReviewedAction?
        init(snapshot: DryingSnapshot, initialDraft: DryingSettings) {
            expectedBinding = snapshot.observation.binding; unit = snapshot.unit
            reportedSettings = snapshot.reportedSettings
            self.initialDraft = initialDraft; draft = initialDraft
        }
        mutating func edit(temperature: String, hours: String) throws {
            guard phase == .editing else { throw Issue.invalidState }
            let edited = try DryingSettings.parse(temperature: temperature, hours: hours)
            try edited.validate(for: unit.kind)
            draft = edited
        }
        mutating func review(start: Bool, latest: DryingSnapshot, readiness: Readiness, now: TimeInterval) throws {
            guard phase == .editing else { throw Issue.invalidState }
            try readiness.requireReady()
            guard latest.observation.binding == expectedBinding, latest.unit == unit else { throw Issue.changedContext }
            try latest.validate(start: start, now: now)
            if start {
                try draft.validate(for: unit.kind)
                guard latest.qualifiedStartSettings == draft else { throw Issue.missingEvidence }
            }
            let intent: StudioControllerIntent = start
                ? .dryStart(amsID: String(unit.id), temperature: draft.temperatureC, minutes: draft.hours * 60)
                : .dryStop(amsID: String(unit.id))
            // Deliberately do not clamp to legacy Intent.parameters()'s40–70°C.
            // Root must update that native/server contract before HT71–85 can send.
            review = .init(intent: intent, binding: expectedBinding, motion: nil, drying: latest)
            phase = .reviewing
        }
        mutating func consume(latest: DryingSnapshot, readiness: Readiness, now: TimeInterval,
                              confirmed: Bool, allPhysicalContentsReviewed: Bool) throws -> ReviewedAction {
            guard phase == .reviewing, let review else { throw Issue.invalidState }
            guard confirmed else { throw Issue.confirmationRequired }
            if case .dryStart = review.intent, !allPhysicalContentsReviewed { throw Issue.contentsReviewRequired }
            try review.validate(latest: latest, readiness: readiness, now: now)
            phase = .consumed
            return review
        }
        mutating func edit() throws {
            guard phase == .reviewing else { throw Issue.invalidState }; review = nil; phase = .editing
        }
        mutating func dismiss() {
            guard phase != .consumed else { return }
            draft = initialDraft; review = nil; phase = .dismissed
        }
    }
}
