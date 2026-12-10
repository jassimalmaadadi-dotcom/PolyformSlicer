import Foundation
import simd

// Pure camera-navigation math for StudioViewport: pinch filtering, pinch/scroll
// arbitration, zoom anchoring, zoom limits, framing and camera transitions.
// Kept free of UIKit so it can be unit-tested. All numbers are starting points
// to tune by feel on a real iPad (the simulator can't make trackpad pinches).

/// Where a pinch comes from: fingers on the screen, or a trackpad (indirect pointer).
enum StudioPinchSource: Equatable, Sendable { case direct, indirect }

struct StudioPinchTuning: Equatable, Sendable {
    /// Applied as `step^exponent`; below 1 damps the pinch.
    var exponent: Double
    /// Largest change one event may make (0.08 = ±8 %); nil means unlimited.
    var perEventLimit: Double?
    /// The cumulative scale must leave 1 ± deadZone before any zoom happens.
    var deadZone: Double
    /// Fraction of the pending zoom applied per event (1 = no smoothing).
    var smoothing: Double

    /// Fingers stay glued to the content: 1:1 after a small dead zone, so a
    /// two-finger pan doesn't creep in or out. 1 % (was 3 %, owner 2 Nov: a
    /// slow pinch waited up to a quarter second before zooming).
    static let direct = StudioPinchTuning(exponent: 1, perEventLimit: nil, deadZone: 0.01, smoothing: 1)
    /// Trackpad: close to 1:1 with the gesture, like Maps or Photos. Each
    /// event applies at once (no smoothing lag); a 1 % dead zone stops creep,
    /// and only a sanity cap (35 %) stops a single bad event from jumping.
    static let indirect = StudioPinchTuning(exponent: 0.95, perEventLimit: 0.35, deadZone: 0.01, smoothing: 1)

    static func tuning(for source: StudioPinchSource) -> StudioPinchTuning { source == .direct ? .direct : .indirect }
}

/// Turns a pinch recognizer's cumulative scale into per-event camera distance factors.
struct StudioPinchZoomFilter: Sendable {
    let tuning: StudioPinchTuning
    /// True once the scale has left the dead zone; stays true until the gesture ends.
    private(set) var engaged = false
    private var lastScale: Double = 1
    /// Log of the zoom still waiting to be applied (smoothing remainder).
    private var pendingLog: Double = 0

    init(source: StudioPinchSource) { tuning = .tuning(for: source) }
    init(tuning: StudioPinchTuning) { self.tuning = tuning }

    /// Whether a cumulative scale is still inside the dead zone around 1.
    static func insideDeadZone(_ scale: Double, deadZone: Double) -> Bool {
        abs(log(scale)) < log(1 + max(0, deadZone))
    }

    /// `step^exponent`, the damping curve.
    static func damped(_ step: Double, exponent: Double) -> Double { pow(step, exponent) }

    /// Limits one step to `1 ± limit` (symmetric in log space: 1.08 and 1/1.08).
    static func clamped(_ step: Double, limit: Double?) -> Double {
        guard let limit, limit > 0 else { return step }
        let bound = log(1 + limit)
        return exp(min(bound, max(-bound, log(step))))
    }

    /// Feeds the recognizer's cumulative scale (1 at the start of the gesture)
    /// and returns the factor to multiply the camera distance by now
    /// (1 means no change; < 1 zooms in).
    mutating func distanceFactor(forCumulativeScale scale: Double) -> Float {
        guard scale.isFinite, scale > 0 else { return 1 }
        if !engaged {
            guard !Self.insideDeadZone(scale, deadZone: tuning.deadZone) else { return 1 }
            engaged = true
            // Start from the dead-zone edge so zoom begins smoothly, not with a jump.
            let edge = 1 + max(0, tuning.deadZone)
            lastScale = scale > 1 ? edge : 1 / edge
        }
        let raw = scale / lastScale
        lastScale = scale
        let step = Self.clamped(Self.damped(raw, exponent: tuning.exponent), limit: tuning.perEventLimit)
        pendingLog += log(step)
        let blend = min(1, max(0.05, tuning.smoothing))
        let applied = pendingLog * blend
        pendingLog -= applied
        let factor = Float(exp(-applied))
        return factor.isFinite && factor > 0 ? factor : 1
    }
}

/// Lets a trackpad pinch and two-finger scroll recognise together, but once the
/// pinch has left its dead zone the scroll is ignored until both have ended.
struct StudioPinchScrollArbiter: Equatable, Sendable {
    private(set) var pinchActive = false
    private(set) var scrollActive = false
    private(set) var scrollSuppressed = false

    var allowsScroll: Bool { !scrollSuppressed }

    mutating func pinchBegan() { pinchActive = true }
    /// The pinch's scale has moved past the dead zone: pinch wins.
    mutating func pinchEngaged() { if pinchActive { scrollSuppressed = true } }
    mutating func pinchEnded() {
        pinchActive = false
        if !scrollActive { scrollSuppressed = false }
    }
    mutating func scrollBegan() { scrollActive = true }
    mutating func scrollEnded() {
        scrollActive = false
        if !pinchActive { scrollSuppressed = false }
    }
}

/// Camera distance limits that work for a small part on a large plate: you can
/// get close to the part and still zoom out to see every plate.
struct StudioZoomLimits: Equatable, Sendable {
    static let closestFloor: Float = 2        // mm
    static let closestCeiling: Float = 10     // mm
    static let closestFraction: Float = 0.08  // of the fitted scene radius
    static let farthestMultiple: Float = 10   // of the larger of scene and plate radius

    let minimum: Float
    let maximum: Float

    init(sceneRadius: Float, plateRadius: Float) {
        let scene = sceneRadius.isFinite && sceneRadius > 0 ? sceneRadius : 10
        let plate = plateRadius.isFinite && plateRadius > 0 ? plateRadius : scene
        minimum = max(Self.closestFloor, min(scene * Self.closestFraction, Self.closestCeiling))
        maximum = max(minimum * 2, max(scene, plate) * Self.farthestMultiple)
    }

    /// Clamps a proposed distance. A camera already beyond a limit (after a fit
    /// in a narrow view, say) may move back toward the range without a jump.
    func clamp(_ proposed: Float, from current: Float) -> Float {
        let low = current.isFinite ? min(minimum, current) : minimum
        let high = current.isFinite ? max(maximum, current) : maximum
        return min(high, max(low, proposed))
    }
}

enum StudioViewportNavigation {
    /// A ray must dip at least this much (sine below horizontal) to use the plate plane.
    static let planeGrazingLimit: Float = 0.01
    /// The plate-plane hit may be at most this many camera distances away.
    static let planeReach: Float = 100

    /// The world point a zoom keeps fixed under the pointer (zoom to cursor):
    /// the part surface under it when there is one, else the plate plane
    /// z = 0, else a point on the pointer's ray at the current distance. The
    /// anchor is always on the pointer's ray and never pulled toward the
    /// centre, so the point under the pointer stays there.
    static func cursorAnchor(eye: SIMD3<Float>, ray: SIMD3<Float>, surfaceHit: SIMD3<Float>?, distance: Float) -> SIMD3<Float>? {
        guard allFinite(eye), allFinite(ray), simd_length_squared(ray) > 0, distance.isFinite, distance > 0 else { return nil }
        let direction = simd_normalize(ray)
        if let surfaceHit, allFinite(surfaceHit) { return surfaceHit }
        if direction.z < -planeGrazingLimit {
            let t = -eye.z / direction.z
            if t.isFinite, t > 0, t <= planeReach * distance { return eye + direction * t }
        }
        return eye + direction * distance
    }

    /// Where the ray first enters the box in front of the eye, else nil (a
    /// miss, or an eye inside the box). Preview has no part mesh to pick, so
    /// its printed bounds stand in for the surface under the fingers.
    static func boxEntry(eye: SIMD3<Float>, ray: SIMD3<Float>, minimum: SIMD3<Float>, maximum: SIMD3<Float>) -> SIMD3<Float>? {
        guard allFinite(eye), allFinite(ray), allFinite(minimum), allFinite(maximum), simd_length_squared(ray) > 0 else { return nil }
        let direction = simd_normalize(ray)
        var near: Float = 0, far = Float.greatestFiniteMagnitude
        for axis in 0..<3 {
            if abs(direction[axis]) < 0.000_000_1 {
                if eye[axis] < minimum[axis] || eye[axis] > maximum[axis] { return nil }
            } else {
                let a = (minimum[axis] - eye[axis]) / direction[axis], b = (maximum[axis] - eye[axis]) / direction[axis]
                near = max(near, min(a, b)); far = min(far, max(a, b))
                if near > far { return nil }
            }
        }
        return near > 0 ? eye + direction * near : nil
    }

    /// Scales the camera about `anchor`: the eye moves along the line to the
    /// anchor, so with the view direction unchanged the anchor keeps its spot
    /// on screen. `factor` is the distance factor (< 1 zooms in), already within the zoom limits.
    static func zoomed(target: SIMD3<Float>, distance: Float, about anchor: SIMD3<Float>, factor: Float)
        -> (target: SIMD3<Float>, distance: Float) {
        guard factor.isFinite, factor > 0, allFinite(anchor) else { return (target, distance) }
        return (anchor + (target - anchor) * factor, distance * factor)
    }

    /// The camera's eye for an orbit target, distance, yaw and pitch (as the viewport draws).
    static func eye(target: SIMD3<Float>, distance: Float, yaw: Float, pitch: Float) -> SIMD3<Float> {
        target + distance * orbitBasis(yaw: yaw, pitch: pitch).towardEye
    }

    /// The horizontal axis stays well-defined at both poles and continuous
    /// past them. Pan and perspective fitting use the same basis as drawing.
    static func orbitBasis(yaw: Float, pitch: Float) -> (towardEye: SIMD3<Float>, right: SIMD3<Float>, up: SIMD3<Float>) {
        let towardEye = SIMD3(cos(yaw) * cos(pitch), sin(yaw) * cos(pitch), sin(pitch))
        let right = SIMD3(-sin(yaw), cos(yaw), 0)
        return (towardEye, right, simd_cross(towardEye, right))
    }

    /// The pitch after an orbit drag of `change` radians.
    static func orbitPitch(_ pitch: Float, by change: Float) -> Float {
        guard pitch.isFinite else { return .pi / 4 }
        guard change.isFinite else { return pitch }
        let turn = 2 * Float.pi
        return (pitch.truncatingRemainder(dividingBy: turn) + change.truncatingRemainder(dividingBy: turn))
            .remainder(dividingBy: turn)
    }

    /// The orbit target and distance that frame a box, matching the viewport's fit.
    static func frame(minimum: SIMD3<Float>, maximum: SIMD3<Float>, fieldOfView: Float, aspect: Float,
                      padding: Float = 1.35, minimumRadius: Float = 5) -> (target: SIMD3<Float>, distance: Float)? {
        guard allFinite(minimum), allFinite(maximum), minimum.x <= maximum.x, minimum.y <= maximum.y, minimum.z <= maximum.z,
              fieldOfView.isFinite, fieldOfView > 0 else { return nil }
        let radius = max(simd_length(maximum - minimum) / 2, minimumRadius)
        let safeAspect = aspect.isFinite ? max(aspect, 0.25) : 1
        let halfAngle = min(fieldOfView / 2, atan(tan(fieldOfView / 2) * safeAspect))
        return ((minimum + maximum) / 2, radius / sin(halfAngle) * padding)
    }

    private static func allFinite(_ value: SIMD3<Float>) -> Bool { value.x.isFinite && value.y.isFinite && value.z.isFinite }
}

/// A short eased move of the orbit target and distance (yaw and pitch stay put).
struct StudioCameraTransition: Equatable, Sendable {
    static let standardDuration: Double = 0.3

    let fromTarget: SIMD3<Float>
    let toTarget: SIMD3<Float>
    let fromDistance: Float
    let toDistance: Float
    let duration: Double

    init(fromTarget: SIMD3<Float>, toTarget: SIMD3<Float>, fromDistance: Float, toDistance: Float,
         duration: Double = StudioCameraTransition.standardDuration) {
        self.fromTarget = fromTarget
        self.toTarget = toTarget
        self.fromDistance = fromDistance
        self.toDistance = toDistance
        self.duration = duration
    }

    /// Ease-out cubic: quick start, gentle settle.
    static func ease(_ t: Double) -> Double {
        let x = min(1, max(0, t))
        return 1 - pow(1 - x, 3)
    }

    /// The camera at `elapsed` seconds. Distance moves in log space so the
    /// apparent zoom speed is even.
    func state(at elapsed: Double) -> (target: SIMD3<Float>, distance: Float, finished: Bool) {
        guard duration > 0, elapsed < duration, elapsed.isFinite else { return (toTarget, toDistance, true) }
        let k = Float(Self.ease(elapsed / duration))
        let target = fromTarget + (toTarget - fromTarget) * k
        let distance: Float
        if fromDistance > 0, toDistance > 0 {
            distance = exp(log(fromDistance) + (log(toDistance) - log(fromDistance)) * k)
        } else {
            distance = fromDistance + (toDistance - fromDistance) * k
        }
        return (target, distance, false)
    }
}
