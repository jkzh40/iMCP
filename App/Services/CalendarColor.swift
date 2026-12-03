import CoreGraphics
import EventKit
import Foundation

/// The colors of reminder lists and event calendars, as the tools accept and return them:
/// one of Reminders' color names or `#RRGGBB`.
enum CalendarColor {
    struct InvalidColor: LocalizedError, CustomStringConvertible, Equatable {
        let message: String

        var errorDescription: String? { message }
        var description: String { message }
    }

    struct RGB: Equatable {
        var red: Double
        var green: Double
        var blue: Double

        var hex: String {
            func byte(_ value: Double) -> Int { Int((value * 255).rounded()) }
            return String(format: "#%02X%02X%02X", byte(red), byte(green), byte(blue))
        }

        init(red: Double, green: Double, blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        init(hex: UInt32) {
            self.init(
                red: Double((hex >> 16) & 0xFF) / 255,
                green: Double((hex >> 8) & 0xFF) / 255,
                blue: Double(hex & 0xFF) / 255
            )
        }
    }

    static let parameterDescription =
        "red, orange, yellow, green, blue, purple, brown, gray, cyan, teal, or #RRGGBB"

    /// Reminders' color names, with the system palette values.
    static let named: [String: RGB] = [
        "red": RGB(hex: 0xFF3B30), "orange": RGB(hex: 0xFF9500), "yellow": RGB(hex: 0xFFCC00),
        "green": RGB(hex: 0x34C759), "blue": RGB(hex: 0x007AFF), "purple": RGB(hex: 0xAF52DE),
        "brown": RGB(hex: 0xA2845E), "gray": RGB(hex: 0x8E8E93), "grey": RGB(hex: 0x8E8E93),
        "cyan": RGB(hex: 0x32ADE6), "teal": RGB(hex: 0x30B0C7),
    ]

    static func parse(_ string: String) throws -> RGB {
        let text = string.trimmingCharacters(in: .whitespaces).lowercased()
        if let named = named[text] { return named }
        if text.hasPrefix("#"), text.count == 7, let value = UInt32(text.dropFirst(), radix: 16) {
            return RGB(hex: value)
        }
        throw InvalidColor(message: "Unknown color \"\(string)\". Use \(parameterDescription).")
    }

    /// The color a present `color` argument asks for, or nil when the argument is absent.
    static func cgColor(from value: Value?) throws -> CGColor? {
        switch value {
        case nil: return nil
        case .string(let text):
            let rgb = try parse(text)
            return CGColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
        default:
            throw InvalidColor(message: "color must be a string.")
        }
    }

    static func hex(of calendar: EKCalendar) -> String? {
        guard let cgColor = calendar.cgColor,
            let srgb = cgColor.converted(
                to: CGColorSpace(name: CGColorSpace.sRGB)!,
                intent: .defaultIntent,
                options: nil
            ),
            let c = srgb.components, c.count >= 3
        else { return nil }
        return RGB(red: Double(c[0]), green: Double(c[1]), blue: Double(c[2])).hex
    }
}
