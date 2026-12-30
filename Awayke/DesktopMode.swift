//
//  DesktopMode.swift
//  Awayke
//
//  Tells whether macOS itself is blocking closed-lid sleep. On Apple silicon,
//  powerd does that while an external screen is connected and the Mac is on
//  AC power, using the same kernel flag as ClamshellWakeKeeper.
//

import CoreGraphics
import Foundation
import IOKit
import IOKit.ps

nonisolated enum DesktopMode {

    /// Each check that fails returns false, so Awayke clears its override.
    /// A wrong "true" is the worse mistake: powerd would not know about the
    /// flag, and the Mac would stay awake in a bag.
    static func isActive(
        copyPowerSourcesInfo: () -> Unmanaged<CFTypeRef>? = IOPSCopyPowerSourcesInfo
    ) -> Bool {
        #if arch(arm64)
        return isOnACPower(copyPowerSourcesInfo()) && hasOnlineExternalScreen()
            && hasExternalScreenHardware()
        #else
        // Intel kernels track the external screen in a separate flag, so
        // clearing the override there does not start a sleep.
        return false
        #endif
    }

    private static func isOnACPower(_ info: Unmanaged<CFTypeRef>?) -> Bool {
        guard let powerSources = info?.takeRetainedValue() else {
            return false
        }
        let provider = IOPSGetProvidingPowerSourceType(powerSources)?
            .takeUnretainedValue() as String?
        return provider == kIOPMACPowerKey
    }

    private static func hasOnlineExternalScreen() -> Bool {
        var screenCount: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &screenCount) == .success else {
            return false
        }
        var screens = [CGDirectDisplayID](repeating: 0, count: Int(screenCount))
        guard CGGetOnlineDisplayList(screenCount, &screens, &screenCount) == .success else {
            return false
        }
        return screens.prefix(Int(screenCount)).contains { CGDisplayIsBuiltin($0) == 0 }
    }

    /// CoreGraphics also lists software screens, such as Sidecar and virtual
    /// displays. A physical one has a framebuffer that is marked external and
    /// has read the screen's attributes.
    private static func hasExternalScreenHardware() -> Bool {
        var iterator = io_iterator_t(IO_OBJECT_NULL)
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("IOMobileFramebuffer"),
            &iterator
        ) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iterator) }

        while case let framebuffer = IOIteratorNext(iterator), framebuffer != IO_OBJECT_NULL {
            defer { IOObjectRelease(framebuffer) }
            let isExternal = property("external", of: framebuffer) as? Bool ?? false
            if isExternal, property("DisplayAttributes", of: framebuffer) != nil {
                return true
            }
        }
        return false
    }

    private static func property(_ key: String, of service: io_service_t) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
    }
}
