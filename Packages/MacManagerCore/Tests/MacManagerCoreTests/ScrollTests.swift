import CoreGraphics
import Foundation
import Testing
@testable import MacManagerCore

private func wheel(continuous: Bool) throws -> CGEvent {
    let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: continuous ? .pixel : .line,
                                    wheelCount: 2, wheel1: 4, wheel2: -2, wheel3: 0))
    event.setIntegerValueField(.scrollWheelEventIsContinuous, value: continuous ? 1 : 0)
    return event
}

@Test func wheelReversalPreservesMagnitudeMetadataAndContinuousFlag() throws {
    #expect(ScrollEventTransformer.available)
    for continuous in [true, false] {
        let event = try wheel(continuous: continuous)
        let integers: [CGEventField] = [.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2,
                                        .scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2]
        let doubles: [CGEventField] = [.scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2]
        for (index, field) in integers.enumerated() { event.setIntegerValueField(field, value: Int64(index + 1) * -3) }
        for (index, field) in doubles.enumerated() { event.setDoubleValueField(field, value: Double(index + 1) * 0.25) }
        let originalIntegers = integers.map { event.getIntegerValueField($0) }
        let originalDoubles = doubles.map { event.getDoubleValueField($0) }
        event.flags = [.maskShift, .maskAlternate]
        event.timestamp = 123456
        event.setIntegerValueField(.scrollWheelEventScrollCount, value: 7)
        #expect(ScrollEventTransformer.reverse(event, source: .mouse))
        #expect(integers.map { event.getIntegerValueField($0) } == originalIntegers.map { -$0 })
        #expect(doubles.map { event.getDoubleValueField($0) } == originalDoubles.map { -$0 })
        #expect(event.flags == [.maskShift, .maskAlternate] && event.timestamp == 123456)
        #expect(event.getIntegerValueField(.scrollWheelEventIsContinuous) == (continuous ? 1 : 0))
        #expect(event.getIntegerValueField(.scrollWheelEventScrollCount) == 7)
        #expect(ScrollEventTransformer.reverse(event, source: .mouse))
        #expect(integers.map { event.getIntegerValueField($0) } == originalIntegers)
        #expect(doubles.map { event.getDoubleValueField($0) } == originalDoubles)
    }
}

@Test func gesturesMomentumAndNonScrollEventsAreNeverChanged() throws {
    for field: CGEventField in [.scrollWheelEventScrollPhase, .scrollWheelEventMomentumPhase,
                                .scrollWheelEventMomentumOptionPhase] {
        for phase: Int64 in [1, 2, 4, 8, 16, 128] {
            let event = try wheel(continuous: true)
            event.setIntegerValueField(field, value: phase)
            let before = event.data
            #expect(!ScrollEventTransformer.reverse(event, source: .trackpad))
            #expect(event.data == before)
        }
    }
    let event = try wheel(continuous: false)
    event.type = .mouseMoved
    let before = event.data
    #expect(!ScrollEventTransformer.reverse(event, source: .mouse))
    #expect(event.data == before)
}

@Test func classifierRecognizesWheelAndTouchesWithoutDeviceModels() {
    var classifier = ScrollSourceClassifier()
    let wheel = classifier.classify(continuous: false, momentum: 0, at: 1)
    #expect(wheel == .mouse)
    let smoothMouse = classifier.classify(continuous: true, momentum: 0, at: 2)
    #expect(smoothMouse == .mouse)
    classifier.observeTouches(2, at: 3)
    let trackpad = classifier.classify(continuous: true, momentum: 0, at: 3.01)
    #expect(trackpad == .trackpad)
    let beginInertia = classifier.classify(continuous: true, momentum: 1, at: 3.1)
    #expect(beginInertia == .trackpad)
    let inertia = classifier.classify(continuous: true, momentum: 2, at: 4)
    #expect(inertia == .trackpad)
    let mouseAgain = classifier.classify(continuous: true, momentum: 0, at: 5)
    #expect(mouseAgain == .mouse)
    classifier.observeTouches(1, at: 6)
    let singleTouchMouse = classifier.classify(continuous: true, momentum: 0, at: 6.01)
    #expect(singleTouchMouse == .mouse)
}

@Test func classifierPreservesGestureContextBetweenTouchPackets() {
    var classifier = ScrollSourceClassifier()
    classifier.observeTouches(2, at: 10)
    let start = classifier.classify(continuous: true, momentum: 0, at: 10.01)
    let continuing = classifier.classify(continuous: true, momentum: 0, at: 10.1)
    #expect(start == .trackpad && continuing == .trackpad)
    let discreteMouse = classifier.classify(continuous: false, momentum: 0, at: 10.2)
    #expect(discreteMouse == .mouse)
    classifier.observeTouches(2, at: 10.21)
    let resumedTrackpad = classifier.classify(continuous: true, momentum: 0, at: 10.22)
    #expect(resumedTrackpad == .trackpad)
    classifier = ScrollSourceClassifier()
    let orphanMomentum = classifier.classify(continuous: true, momentum: 2, at: 20)
    #expect(orphanMomentum == .unknown)
}

@Test func invalidDeltaLeavesAllAxesUnchanged() throws {
    let event = try wheel(continuous: false)
    event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(Int32.min))
    let before = event.data
    #expect(!ScrollEventTransformer.reverse(event, source: .mouse))
    #expect(event.data == before)
}

/// A horizontal field that cannot be negated must leave vertical-only reversal available.
@Test func invalidDeltaOnUnselectedAxisDoesNotBlockSelectedAxis() throws {
    let event = try wheel(continuous: false)
    event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: Int64(Int32.min))
    let original = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
    #expect(original != 0)
    #expect(ScrollEventTransformer.reverse(event, source: .mouse, axes: .init(vertical: true, horizontal: false)))
    #expect(event.getIntegerValueField(.scrollWheelEventDeltaAxis1) == -original)
    #expect(event.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == Int64(Int32.min))
}

@Test func timeoutRecoveryIsBoundedAndResetsAfterOneMinute() {
    var policy = ScrollTapRecovery()
    let results = [100.0, 101, 102, 103, 159.9, 160, .nan].map { policy.shouldRetry(at: $0) }
    #expect(results == [true, true, true, false, false, true, false])
}

@MainActor
private final class FakeScrollDriver: ScrollDriving {
    var onStateChange: (@MainActor @Sendable () -> Void)?
    var permission: ScrollPermission = .accessibility
    var state: ScrollDriverState = .stopped
    var starts = 0
    var requests = 0
    var settingsOpened = 0
    func start() { starts += 1; state = .active }
    func stop() { state = .stopped }
    func requestPermission() { requests += 1 }
    func openPermissionSettings() { settingsOpened += 1 }
    var axes = ScrollAxes()
    func setAxes(_ axes: ScrollAxes) { self.axes = axes }
}

@MainActor @Test func scrollStartsOnlyWithIntentAndPermissionWithoutPromptOnLaunch() {
    let driver = FakeScrollDriver()
    let service = ScrollService(enabled: true, driver: driver)
    service.refresh()
    #expect(service.status == .permissionRequired && driver.requests == 0 && driver.starts == 0)
    service.setEnabled(false)
    #expect(service.status == .off)
    service.setEnabled(true)
    #expect(driver.requests == 1 && driver.starts == 0)
    service.showPermissionSettings()
    #expect(driver.settingsOpened == 1)
    driver.permission = .inputMonitoring
    service.refresh()
    #expect(service.status == .inputMonitoringRequired && driver.starts == 0)
    service.showPermissionSettings()
    #expect(driver.settingsOpened == 2)
    driver.permission = .granted
    service.refresh(); service.refresh()
    #expect(service.status == .active && driver.starts == 1)
    driver.permission = .accessibility
    service.refresh()
    #expect(service.enabled && service.status == .permissionRequired && driver.state == .stopped)
    driver.permission = .granted
    service.refresh()
    #expect(service.status == .active && driver.starts == 2)
}

@MainActor @Test func sleepDisableAndTerminationStopScrollWithoutLosingIntent() {
    let driver = FakeScrollDriver()
    driver.permission = .granted
    let service = ScrollService(enabled: true, driver: driver)
    service.refresh()
    service.setSuspended(true)
    #expect(service.enabled && service.status == .suspended && driver.state == .stopped)
    service.setSuspended(false)
    #expect(driver.starts == 2)
    service.setSuspended(true)
    service.setEnabled(false)
    service.setSuspended(false)
    #expect(service.status == .off && driver.starts == 2)
    service.setEnabled(true)
    service.shutdown()
    service.refresh(); service.retry(); service.setSuspended(false)
    #expect(driver.state == .stopped && service.status == .off && driver.starts == 3)
}

@MainActor @Test func interruptedOrFailedTapRequiresExplicitRetry() {
    for failure: ScrollDriverState in [.interrupted, .failed] {
        let driver = FakeScrollDriver()
        driver.permission = .granted
        let service = ScrollService(enabled: true, driver: driver)
        service.refresh()
        driver.state = failure
        service.refresh(); service.refresh()
        #expect(driver.starts == 1)
        #expect(service.status == (failure == .failed ? .failed : .interrupted))
        service.retry()
        #expect(driver.starts == 2 && service.status == .active)
    }
}

@Test func executableIdentityDistinguishesMovesFromReplacementAndRemoval() {
    let original = ExecutableIdentity(device: 1, inode: 2)
    let replacement = ExecutableIdentity(device: 1, inode: 3)
    #expect(ExecutableIdentityState.evaluate(original: original, atLaunchPath: original, runningFileExists: true) == .unchanged)
    #expect(ExecutableIdentityState.evaluate(original: original, atLaunchPath: nil, runningFileExists: true) == .moved)
    #expect(ExecutableIdentityState.evaluate(original: original, atLaunchPath: replacement, runningFileExists: true) == .invalidated)
    #expect(ExecutableIdentityState.evaluate(original: original, atLaunchPath: nil, runningFileExists: false) == .invalidated)
    #expect(ExecutableIdentityState.evaluate(original: original, atLaunchPath: original, runningFileExists: false) == .invalidated)
}

@MainActor @Test func executableInvalidationPermanentlyBlocksScrollRecovery() {
    let driver = FakeScrollDriver()
    driver.permission = .granted
    let service = ScrollService(enabled: true, driver: driver)
    service.refresh()
    service.invalidateExecutable()
    service.invalidateExecutable()
    driver.onStateChange?()
    service.retry()
    service.setSuspended(true)
    service.setSuspended(false)
    service.setEnabled(false)
    service.setEnabled(true)
    service.refresh()
    #expect(service.enabled && service.status == .executableReplaced)
    #expect(driver.starts == 1 && driver.state == .stopped && driver.requests == 0)
}

@MainActor @Test func mouseReversalDefaultsOffAndPersists() throws {
    let suite = "MacManagerScrollTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let preferences = PreferencesStore(defaults: defaults)
    #expect(!preferences.reverseMouseScroll)
    preferences.reverseMouseScroll = true
    #expect(PreferencesStore(defaults: defaults).reverseMouseScroll)
    preferences.reverseMouseScroll = false
    #expect(!PreferencesStore(defaults: defaults).reverseMouseScroll)
}

@Test func mouseCannotTakeOwnershipOfTrackpadGlideOrGestureEnd() {
    var classifier = ScrollSourceClassifier()
    classifier.observeTouches(2, at: 1)
    let start = classifier.classify(continuous: true, momentum: 0, phase: 1, at: 1.01)
    let mouse = classifier.classify(continuous: false, momentum: 0, at: 1.02)
    let end = classifier.classify(continuous: true, momentum: 0, phase: 4, at: 1.03)
    let glide = classifier.classify(continuous: true, momentum: 1, at: 1.04)
    let smoothMouse = classifier.classify(continuous: true, momentum: 0, at: 1.05)
    let glideContinues = classifier.classify(continuous: true, momentum: 2, at: 1.06)
    let glideEnds = classifier.classify(continuous: true, momentum: 3, at: 1.07)
    #expect([start, mouse, end, glide, smoothMouse, glideContinues, glideEnds]
        == [.trackpad, .mouse, .trackpad, .trackpad, .mouse, .trackpad, .trackpad])
}

/// Alternates the continuous flag during one glide and checks that ownership survives until the end.
@Test func momentumPhaseTakesPriorityOverMissingContinuousFlag() {
    var classifier = ScrollSourceClassifier()
    classifier.observeTouches(2, at: 1)
    #expect(classifier.classify(continuous: true, momentum: 0, phase: 1, at: 1.01) == .trackpad)
    #expect(classifier.classify(continuous: false, momentum: 1, at: 1.02) == .trackpad)
    #expect(classifier.classify(continuous: true, momentum: 2, at: 1.03) == .trackpad)
    #expect(classifier.classify(continuous: false, momentum: 3, at: 1.04) == .trackpad)
    #expect(classifier.classify(continuous: false, momentum: 2, at: 1.05) == .unknown)
}

/// Lets touch evidence age during a phased gesture and checks cancellation clears the momentum candidate.
@Test func phasedTrackpadGestureKeepsOwnershipFromMayBeginThroughCancellation() {
    var classifier = ScrollSourceClassifier()
    classifier.observeTouches(2, at: 1)
    #expect(classifier.classify(continuous: true, momentum: 0, phase: 128, at: 1.01) == .trackpad)
    #expect(classifier.classify(continuous: true, momentum: 0, phase: 1, at: 1.02) == .trackpad)
    #expect(classifier.classify(continuous: true, momentum: 0, phase: 2, at: 1.5) == .trackpad)
    #expect(classifier.classify(continuous: true, momentum: 0, phase: 8, at: 1.51) == .trackpad)
    #expect(classifier.classify(continuous: true, momentum: 1, at: 1.52) == .unknown)
}

/// Compares unrelated wheel input with a recent continuous gesture that can seed one glide.
@Test func orphanMomentumDoesNotInheritAnOldWheelEvent() {
    var classifier = ScrollSourceClassifier()
    #expect(classifier.classify(continuous: false, momentum: 0, at: 1) == .mouse)
    #expect(classifier.classify(continuous: true, momentum: 1, at: 2) == .unknown)
    #expect(classifier.classify(continuous: true, momentum: 0, at: 3) == .mouse)
    #expect(classifier.classify(continuous: true, momentum: 1, at: 3.1) == .mouse)
    #expect(classifier.classify(continuous: true, momentum: 3, at: 3.2) == .mouse)
    #expect(classifier.classify(continuous: true, momentum: 1, at: 4) == .unknown)
}

/// Switches devices before momentum starts to verify the new continuous source owns the glide.
@Test func identifiedPhaseLessMouseCanStartItsOwnGlideAfterTrackpad() throws {
    var classifier = ScrollSourceClassifier()
    let event = try wheel(continuous: true)
    event.setIntegerValueField(.scrollWheelEventScrollPhase, value: 4)
    #expect(classifier.classify(event, identified: .trackpad, at: 1) == .trackpad)
    event.setIntegerValueField(.scrollWheelEventScrollPhase, value: 0)
    #expect(classifier.classify(event, identified: .mouse, at: 1.01) == .mouse)
    event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: 1)
    #expect(classifier.classify(event, at: 1.02) == .mouse)
}

@MainActor @Test func permissionStatusRefreshesIndependentlyAndRetryStartsWhenGranted() {
    final class PermissionDriver: ScrollDriving {
        var accessibilityGranted = false
        var inputMonitoringGranted = true
        var permission: ScrollPermission {
            !accessibilityGranted ? .accessibility : (inputMonitoringGranted ? .granted : .inputMonitoring)
        }
        var state: ScrollDriverState = .stopped
        func start() { state = .active }
        func stop() { state = .stopped }
        func requestPermission() {}
        func openPermissionSettings() {}
        func setAxes(_ axes: ScrollAxes) {}
    }
    let driver = PermissionDriver()
    let service = ScrollService(enabled: true, driver: driver)
    service.refresh()
    #expect(!service.accessibilityGranted && service.inputMonitoringGranted)
    #expect(service.status == .permissionRequired)
    driver.accessibilityGranted = true
    service.retry()
    #expect(service.status == .active)
    driver.inputMonitoringGranted = false
    service.refresh()
    #expect(service.accessibilityGranted && !service.inputMonitoringGranted)
    #expect(service.status == .inputMonitoringRequired && driver.state == .stopped)
}

@MainActor @Test func driverCallbackReportsInterruptionWithoutPermissionPollingAndIgnoresLateEvents() {
    let driver = FakeScrollDriver()
    driver.permission = .granted
    let service = ScrollService(enabled: true, driver: driver)
    service.refresh()
    driver.state = .interrupted
    driver.onStateChange?()
    #expect(service.status == .interrupted)
    #expect(driver.starts == 1)
    driver.permission = .inputMonitoring
    service.refresh()
    driver.onStateChange?()
    #expect(service.status == .inputMonitoringRequired)
    driver.permission = .granted
    service.refresh()
    service.setEnabled(false)
    driver.state = .failed
    driver.onStateChange?()
    #expect(service.status == .off)
    service.setEnabled(true)
    service.setSuspended(true)
    driver.state = .active
    driver.onStateChange?()
    #expect(service.status == .suspended)
    service.shutdown()
    driver.onStateChange?()
    #expect(service.status == .off)
}

@Test func independentScrollAxesPreserveUnselectedAxisAndTrackpad() throws {
    for continuous in [false, true] {
        for axes in [ScrollAxes(), ScrollAxes(vertical: true, horizontal: false),
                     ScrollAxes(vertical: false, horizontal: true), ScrollAxes(vertical: false, horizontal: false)] {
            let event = try wheel(continuous: continuous)
            let line: [CGEventField] = [.scrollWheelEventDeltaAxis1, .scrollWheelEventDeltaAxis2]
            let point: [CGEventField] = [.scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2]
            let fixed: [CGEventField] = [.scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2]
            for i in 0..<2 {
                event.setIntegerValueField(line[i], value: 0)
                event.setDoubleValueField(fixed[i], value: Double(i + 1) * 0.25)
                event.setIntegerValueField(point[i], value: Int64(i + 1) * -4)
            }
            let originalPoints = point.map { event.getIntegerValueField($0) }
            let originalFixed = fixed.map { event.getDoubleValueField($0) }
            let before = event.data
            #expect(!ScrollEventTransformer.reverse(event, source: .trackpad, axes: axes))
            #expect(!ScrollEventTransformer.reverse(event, source: .unknown, axes: axes))
            #expect(event.data == before)
            #expect(ScrollEventTransformer.reverse(event, source: .mouse, axes: axes) == (axes.vertical || axes.horizontal))
            for (i, reversed) in [axes.vertical, axes.horizontal].enumerated() {
                #expect(event.getIntegerValueField(line[i]) == 0)
                #expect(event.getIntegerValueField(point[i]) == originalPoints[i] * (reversed ? -1 : 1))
                #expect(event.getDoubleValueField(fixed[i]) == originalFixed[i] * (reversed ? -1 : 1))
            }
            if !axes.vertical && !axes.horizontal { #expect(event.data == before) }
        }
    }
}

@MainActor @Test func scrollAxisDefaultsMigrateAndSavedChoicesSurviveRelaunch() throws {
    let suite = "MacManagerTests.ScrollAxes.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(true, forKey: "preferences.reverseMouseScroll")
    let preferences = PreferencesStore(defaults: defaults)
    #expect(preferences.reverseMouseScroll && preferences.scrollAxes == ScrollAxes())
    preferences.reverseHorizontalMouseScroll = false
    let restored = PreferencesStore(defaults: defaults)
    #expect(restored.reverseMouseScroll && restored.reverseVerticalMouseScroll && !restored.reverseHorizontalMouseScroll)
    restored.reverseVerticalMouseScroll = false
    restored.reverseHorizontalMouseScroll = true
    #expect(PreferencesStore(defaults: defaults).scrollAxes == ScrollAxes(vertical: false, horizontal: true))
}

@MainActor @Test func scrollAxisUpdatesDoNotRestartOrPromptAndSurviveSuspension() {
    let driver = FakeScrollDriver()
    driver.permission = .granted
    let axes = ScrollAxes(vertical: true, horizontal: false)
    let service = ScrollService(enabled: true, driver: driver, axes: axes)
    service.refresh()
    #expect(driver.axes == axes && driver.starts == 1)
    let horizontalOnly = ScrollAxes(vertical: false, horizontal: true)
    service.setAxes(horizontalOnly)
    #expect(driver.axes == horizontalOnly && driver.starts == 1 && driver.requests == 0)
    service.setSuspended(true)
    service.setSuspended(false)
    #expect(driver.axes == horizontalOnly && driver.starts == 2)
    service.shutdown()
    service.setAxes(axes)
    #expect(driver.axes == horizontalOnly)
}

/// Checks the off, active, and off transitions without changing the main preference.
@MainActor @Test func scrollWithBothAxesOffDoesNotStartOrAskForPermissions() {
    let driver = FakeScrollDriver()
    let noAxes = ScrollAxes(vertical: false, horizontal: false)
    let service = ScrollService(enabled: false, driver: driver, axes: noAxes)
    service.setEnabled(true)
    service.showPermissionSettings()
    #expect(service.enabled && service.status == .off)
    #expect(driver.requests == 0 && driver.settingsOpened == 0 && driver.starts == 0)
    driver.permission = .granted
    service.setAxes(.init(vertical: true, horizontal: false))
    #expect(service.status == .active && driver.starts == 1)
    service.setAxes(noAxes)
    #expect(service.enabled && service.status == .off && driver.state == .stopped)
}

/// Covers both suspension and shutdown when an enable or settings action would otherwise prompt.
@MainActor @Test func suspendedOrTerminatedScrollCannotRequestPermission() {
    let driver = FakeScrollDriver()
    let service = ScrollService(enabled: false, driver: driver)
    service.setSuspended(true)
    service.setEnabled(true)
    service.showPermissionSettings()
    #expect(service.status == .suspended && driver.requests == 0 && driver.settingsOpened == 0)
    service.shutdown()
    service.setEnabled(false)
    service.showPermissionSettings()
    service.setEnabled(true)
    #expect(service.status == .off && driver.requests == 0 && driver.settingsOpened == 0)
}
