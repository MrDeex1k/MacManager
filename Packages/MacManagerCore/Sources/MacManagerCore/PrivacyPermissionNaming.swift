// Permission naming compatibility inspired by Tinycast 3454879b42.
// Copyright (C) 2026 Abue Ammar. AGPL-3.0-or-later; used under version 3.
// Modified 2026-12-22: localization keys instead of localized resources.
import Foundation

/// Resolves the Privacy & Security name of the permission checked by `AXIsProcessTrusted`.
/// macOS 26 calls it Accessibility, macOS 27.0 to 27.2 Device Control and Data Access,
/// and macOS 27.3 or later System & App Protection Override.
public enum PrivacyPermissionNaming {
    public static func appControlNameKey(
        version: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> String {
        switch (version.majorVersion, version.minorVersion) {
        case (...26, _): "permission.accessibility"
        case (27, ...2): "permission.deviceControl"
        default: "permission.protectionOverride"
        }
    }
}
