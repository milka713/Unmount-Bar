import AppKit
import SwiftUI
import Testing
import UserNotifications
@testable import UnmountBar
@testable import UnmountBarCore

@MainActor
@Suite("Eject coordinator")
struct CoordinatorTests {
    final class Seen {
        var asked: [BlockedStage] = []
        var answers: [BlockedChoice] = []
        var failures: [String?] = []
        var ejected: [String] = []
        var confirm = true
        var confirms: [(String, Bool)] = []
        var passwords: [String?] = []
        var passwordErrors: [String?] = []
        var mountFailures: [String?] = []
    }

    func ui(_ seen: Seen) -> EjectCoordinator.UI {
        EjectCoordinator.UI(
            ask: { seen.asked.append($0.stage); return seen.answers.isEmpty ? .cancel : seen.answers.removeFirst() },
            showFailure: { _, message in seen.failures.append(message) },
            confirmQuit: { title, privileged in seen.confirms.append((title, privileged)); return seen.confirm },
            ejected: { seen.ejected.append($0.id) },
            askPassword: { _, error in
                seen.passwordErrors.append(error)
                return seen.passwords.isEmpty ? nil : seen.passwords.removeFirst()
            },
            showMountFailure: { _, message in seen.mountFailures.append(message) })
    }

    @Test func ejectNotifiesAndTracksProgress() async {
        let seen = Seen()
        let c = EjectCoordinator(services: ScriptedServices(eject: [.ejected]), mounter: ScriptedMounter(), ui: ui(seen))
        var changes: [String] = []
        c.onChange = { changes.append("change \(c.isBusy)") }
        c.onFinished = { _, _, outcome in changes.append("finished \(outcome == .ejected)") }
        let drive = makeDrive()
        let task = c.start(drive)
        #expect(c.isEjecting("disk4"))
        #expect(c.isBusy)
        #expect(c.start(drive) == nil, "one eject per drive at a time")
        #expect(await task?.value == .ejected)
        #expect(!c.isBusy)
        #expect(changes == ["change true", "finished true", "change false"])
        #expect(seen.ejected == ["disk4"])
        #expect(seen.failures.isEmpty)
    }

    @Test func failureIsShown() async {
        let seen = Seen()
        let c = EjectCoordinator(services: ScriptedServices(eject: [.failed(status: 1, message: "Broken")]), mounter: ScriptedMounter(), ui: ui(seen))
        var alerts = 0
        c.willAlert = { alerts += 1 }
        #expect(await c.start(makeDrive())?.value == .failed(message: "Broken"))
        #expect(seen.failures == ["Broken"])
        #expect(alerts == 1, "the menu closes before the alert")
        #expect(seen.ejected.isEmpty)
    }

    @Test func cancelledIsQuiet() async {
        let seen = Seen()
        let services = ScriptedServices(eject: [.busy(dissenter: nil)], scans: [[makeBlocker(9)]])
        services.ejectResults += [.busy(dissenter: nil), .busy(dissenter: nil)] // the retries
        let c = EjectCoordinator(services: services, mounter: ScriptedMounter(), ui: ui(seen))
        var alerts = 0
        c.willAlert = { alerts += 1 }
        c.eject(makeDrive())
        #expect(await until { !c.isBusy })
        #expect(seen.asked == [.blocked])
        #expect(alerts == 1)
        #expect(seen.failures.isEmpty)
        #expect(seen.ejected.isEmpty)
    }

    @Test func quitAsksFirst() async {
        let seen = Seen()
        let services = ScriptedServices(eject: [])
        let c = EjectCoordinator(services: services, mounter: ScriptedMounter(), ui: ui(seen))
        var alerts = 0
        c.willAlert = { alerts += 1 }
        seen.confirm = false
        #expect(c.confirmAndQuit(makeBlocker(7, privileged: true), title: "Spotlight") == nil)
        #expect(seen.confirms.map(\.0) == ["Spotlight"])
        #expect(seen.confirms.map(\.1) == [true])
        #expect(services.terminated.isEmpty)
        seen.confirm = true
        c.quit(makeBlocker(8), title: "vlc")
        #expect(await until { services.terminated == [[8]] })
        #expect(alerts == 2)
    }

    @Test func ejectAllGoesOneAfterAnother() async {
        let seen = Seen()
        let c = EjectCoordinator(services: ScriptedServices(eject: [.ejected, .failed(status: 1, message: "x")]), mounter: ScriptedMounter(), ui: ui(seen))
        var started: [String] = []
        c.onChange = { started.append(c.activities.keys.sorted().joined(separator: ",")) }
        let outcomes = await c.startAll([makeDrive(id: "disk4"), makeDrive(id: "disk6")]).value
        #expect(outcomes == [.ejected, .failed(message: "x")])
        #expect(started == ["disk4", "", "disk6", ""], "never two at once")
        c.ejectAll([])
    }

    @Test func notificationText() {
        let usb = Notifier.content(for: makeDrive(kind: .usb))
        #expect(usb.title == "“Photos” can be unplugged")
        #expect(usb.body == "The disk has been ejected safely.")
        let image = Notifier.content(for: makeDrive(kind: .diskImage))
        #expect(image.title == "“Photos” can be unplugged")
        #expect(image.body.isEmpty)
        let network = Notifier.content(for: makeDrive(kind: .network))
        #expect(network.title == "“Photos” disconnected")
        #expect(network.body.isEmpty)
    }

    @Test func liveUIIsWired() {
        // The live wiring exists; showing it needs a person at the screen.
        _ = EjectCoordinator.UI.live
        _ = EjectCoordinator(services: SystemEjectServices(ejector: Ejector()), mounter: Mounter())
    }
}

@MainActor
@Suite("Blocked alert")
struct BlockedAlertTests {
    func context(_ stage: BlockedStage, blockers: [Blocker] = [makeBlocker(11, "vlc")], dissenter: pid_t? = nil) -> BlockedContext {
        BlockedContext(drive: makeDrive(), stage: stage, blockers: blockers, dissenter: dissenter)
    }

    func titles(_ p: BlockedAlert.Prepared) -> [String] { p.alert.buttons.map(\.title) }

    @Test func blockedStage() {
        let p = BlockedAlert.prepare(context(.blocked), scan: { _, _ in [] })
        #expect(p.alert.messageText == "“Photos” can’t be ejected")
        #expect(titles(p) == ["Quit Programs and Eject", "Cancel"])
        #expect(p.choices == [.quitAndEject, .cancel])
        #expect(p.alert.buttons[1].keyEquivalent == "\u{1b}")
        #expect(p.alert.buttons.allSatisfy { !$0.hasDestructiveAction })
        #expect(p.alert.accessoryView != nil)
        #expect(p.model?.blockers.map(\.pid) == [11])
        #expect(!p.alert.informativeText.contains("administrator"))
        #expect(p.alert.icon != nil)
    }

    @Test func stillRunningStage() {
        let p = BlockedAlert.prepare(context(.stillRunning, blockers: [makeBlocker(3, "mds", privileged: true)]), scan: { _, _ in [] })
        #expect(titles(p) == ["Force Quit and Eject", "Cancel", "Eject Anyway"])
        #expect(p.choices == [.forceQuitAndEject, .cancel, .ejectAnyway])
        #expect(p.alert.buttons.map(\.hasDestructiveAction) == [true, false, true])
        #expect(p.alert.informativeText.contains("administrator password"))
    }

    @Test func unknownBlockerStage() {
        let p = BlockedAlert.prepare(context(.unknownBlocker, blockers: [makeBlocker(3, privileged: true)]), scan: { _, _ in [] })
        #expect(titles(p) == ["Try Again", "Cancel", "Eject Anyway"])
        #expect(p.alert.accessoryView == nil)
        #expect(p.model == nil)
        #expect(!p.alert.informativeText.contains("administrator"))
    }

    @Test func answers() {
        let p = BlockedAlert.prepare(context(.stillRunning), scan: { _, _ in [] })
        let first = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        func response(_ i: Int) -> NSApplication.ModalResponse { .init(rawValue: first + i) }
        var confirmations = 0
        #expect(p.choice(for: response(0)) { confirmations += 1; return true } == .forceQuitAndEject)
        #expect(p.choice(for: response(1)) { true } == .cancel)
        #expect(p.choice(for: response(2)) { confirmations += 1; return true } == .ejectAnyway)
        #expect(p.choice(for: response(2)) { false } == .cancel)
        #expect(p.choice(for: response(7)) { true } == .cancel)
        #expect(p.choice(for: .abort) { true } == .cancel)
        #expect(p.choice(for: BlockedAlert.retryResponse) { true } == .retry)
        #expect(confirmations == 1, "only Eject Anyway asks again")
    }

    @Test func otherAlerts() {
        let force = BlockedAlert.forceAlert(makeDrive())
        #expect(force.messageText == "Eject “Photos” anyway?")
        #expect(force.alertStyle == .critical)
        #expect(force.buttons.map(\.title) == ["Eject Anyway", "Cancel"])
        #expect(force.buttons[0].hasDestructiveAction)
        #expect(force.buttons[1].keyEquivalent == "\u{1b}")

        let quit = BlockedAlert.quitAlert("vlc", privileged: false)
        #expect(quit.messageText == "Quit “vlc”?")
        #expect(quit.informativeText.contains("unsaved"))
        #expect(BlockedAlert.quitAlert("Spotlight", privileged: true).informativeText.contains("administrator"))

        #expect(BlockedAlert.failureAlert(makeDrive(), message: "Broken").informativeText == "Broken")
        let generic = BlockedAlert.failureAlert(makeDrive(), message: nil)
        #expect(generic.messageText == "“Photos” couldn’t be ejected")
        #expect(generic.informativeText == "macOS reported an error. Try again in a moment.")
        #expect(generic.buttons.map(\.title) == ["OK"])
    }

    @Test func ejectAllAlert() {
        let alert = BlockedAlert.ejectAllAlert([makeDrive(id: "disk4"), makeDrive(id: "disk6", name: "Backup")])
        #expect(alert.messageText == "Eject all disks?")
        #expect(alert.informativeText == "These disks will be ejected one after another: “Photos”, “Backup”.")
        #expect(alert.buttons.map(\.title) == ["Eject All", "Cancel"])
        #expect(alert.buttons[1].keyEquivalent == "\u{1b}")
    }

    @Test func listFollowsTheDiskAndClears() async {
        let a = makeBlocker(21, "vlc", writing: true), b = makeBlocker(22, "zsh")
        let script = ScanScript([[a], []])
        let model = BlockerListModel(drive: makeDrive(), blockers: [a, b], dissenter: getpid(),
                                     scan: { script.next($0, $1) }, interval: .milliseconds(20))
        var cleared = 0
        model.cleared = { cleared += 1 }
        model.start()
        #expect(model.isRunning)
        #expect(await until { model.blockers == [a] })
        #expect(await until { cleared == 1 })
        #expect(model.blockers.isEmpty)
        #expect(!model.isRunning)
        #expect(script.calls.first?.paths == ["/Volumes/Photos"])
        #expect(script.calls.first?.dissenter == getpid(), "a running dissenter is kept")
    }

    @Test func endedDissenterIsDroppedAndStopEnds() async {
        let gone = unusedPIDs(1)[0]
        let script = ScanScript([[makeBlocker(5)]])
        let model = BlockerListModel(drive: makeDrive(), blockers: [makeBlocker(5)], dissenter: gone,
                                     scan: { script.next($0, $1) }, interval: .milliseconds(20))
        model.start()
        #expect(await until { !script.calls.isEmpty })
        #expect(script.calls.first?.dissenter == nil)
        model.stop()
        #expect(!model.isRunning)
        let calls = script.calls.count
        try? await Task.sleep(for: .milliseconds(100))
        #expect(script.calls.count == calls)
    }

    @Test func listRenders() {
        let model = BlockerListModel(drive: makeDrive(), blockers: [makeBlocker(1, "vlc", writing: true),
                                                                    makeBlocker(2, "Finder"), makeBlocker(3, "zsh")],
                                     dissenter: nil, scan: { _, _ in [] })
        let host = NSHostingView(rootView: BlockerList(model: model))
        host.frame.size = NSSize(width: 340, height: 300)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width == 340)
        #expect(host.fittingSize.height > 3 * 28)
        #expect(host.bitmapImageRepForCachingDisplay(in: host.bounds) != nil)
    }
}
