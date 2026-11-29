import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif

/// Distinguishes JSON numbers from JSON booleans across Apple Foundation (where Bool bridges
/// to `CFBoolean`/`NSNumber`) and swift-corelibs-foundation (Windows/Linux).
enum PlatformJSON {
    static func nonBooleanNumber(_ value: Any) -> NSNumber? {
        #if canImport(CoreFoundation)
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number
        #else
        if value is Bool { return nil }
        return value as? NSNumber
        #endif
    }
}
