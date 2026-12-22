import Foundation
import Testing
@testable import MacManagerCore

@Test(arguments: [
    (26, 0, "permission.accessibility"), (26, 4, "permission.accessibility"),
    (27, 0, "permission.deviceControl"), (27, 2, "permission.deviceControl"),
    (27, 3, "permission.protectionOverride"), (27, 4, "permission.protectionOverride"),
    (28, 0, "permission.protectionOverride")
])
func appControlPermissionNameFollowsTheSystemVersion(major: Int, minor: Int, key: String) {
    let version = OperatingSystemVersion(majorVersion: major, minorVersion: minor, patchVersion: 0)
    #expect(PrivacyPermissionNaming.appControlNameKey(version: version) == key)
}
