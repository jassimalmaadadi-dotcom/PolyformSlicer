import Foundation
import SwiftUI

/// Project filament slots, not physical nozzles or live AMS trays. Keep every
/// serialized entry (including unavailable and virtual slots) at its own index.
struct StudioMaterialColors: Equatable {
    struct Value: Equatable {
        let rgba: SIMD4<Float>

        /// Pinned BitmapCache::parse_color4 accepts #RRGGBB and #RRGGBBAA.
        init?(hex: String) {
            let bytes = Array(hex.utf8)
            guard (bytes.count == 7 || bytes.count == 9), bytes.first == 35 else { return nil }
            func digit(_ byte: UInt8) -> UInt8? {
                switch byte {
                case 48...57: return byte - 48
                case 65...70: return byte - 55
                case 97...102: return byte - 87
                default: return nil
                }
            }
            var result = SIMD4<Float>(0, 0, 0, 1)
            for channel in 0..<(bytes.count / 2) {
                guard let high = digit(bytes[1 + channel * 2]), let low = digit(bytes[2 + channel * 2]) else { return nil }
                result[channel] = Float(high * 16 + low) / 255
            }
            rgba = result
        }

        fileprivate init(rgba: SIMD4<Float>) { self.rgba = rgba }

        var color: Color {
            Color(.sRGB, red: Double(rgba.x), green: Double(rgba.y), blue: Double(rgba.z), opacity: Double(rgba.w))
        }

        /// Match GLVolume's visibility adjustment for dark/clear materials.
        /// The configured RGBA remains available for the UI swatch.
        var renderRGBA: SIMD4<Float> {
            if rgba.w < 0.1 { return SIMD4(1, 1, 1, 0.3) }
            if rgba.x < 0.2 && rgba.y < 0.2 && rgba.z < 0.2 { return SIMD4(0.2, 0.2, 0.2, rgba.w) }
            return rgba
        }

        /// The inspector uses a white surface. Compare WCAG contrast after
        /// compositing alpha so translucent dark swatches also remain legible.
        var usesDarkForeground: Bool {
            func linear(_ value: Float) -> Double {
                let srgb = Double(value * rgba.w + 1 - rgba.w)
                return srgb <= 0.04045 ? srgb / 12.92 : pow((srgb + 0.055) / 1.055, 2.4)
            }
            let luminance = 0.2126 * linear(rgba.x) + 0.7152 * linear(rgba.y) + 0.0722 * linear(rgba.z)
            return (luminance + 0.05) / 0.05 >= 1.05 / (luminance + 0.05)
        }
    }

    static let unavailable = Value(rgba: SIMD4(0.6, 0.6, 0.6, 1))
    private let slots: [Value?]

    init(serialized: String?) {
        // Reject a malformed vector as a whole: salvaging entries could shift
        // a valid color onto the wrong material. Never infer a default or AMS color.
        slots = serialized.flatMap(StudioSettingStringVectorCodec.decode)?.map { Value(hex: $0) } ?? []
    }

    /// A preview-only G-code file owns its palette; missing/invalid entries
    /// remain unknown at their original indices instead of borrowing project colours.
    init(hexValues: [String]) { slots = hexValues.prefix(256).map { Value(hex: $0) } }

    var slotCount: Int { slots.count }
    func configuredValue(at index: Int) -> Value? { slots.indices.contains(index) ? slots[index] : nil }
    func value(at index: Int) -> Value { configuredValue(at: index) ?? Self.unavailable }

    /// The last element is the unknown-slot sentinel. Equality is the GPU cache
    /// key, independent of hex case/quoting and non-rendering profile metadata.
    var renderPalette: [SIMD4<Float>] {
        slots.map { ($0 ?? Self.unavailable).renderRGBA } + [Self.unavailable.renderRGBA]
    }
}
