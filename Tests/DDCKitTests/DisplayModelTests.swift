import Foundation
import Testing
@testable import DDCKit
@testable import MenubarDDCControl

/// The app's handling of one monitor, driven with the simulated one.
@MainActor @Suite struct DisplayModelProbing {
    private func model(_ rig: Rig, name: String = "Other", vendor: UInt32 = 1) -> DisplayModel {
        let display = ExternalDisplay(id: 0xFFFF_FF00, identity: .init(vendor: vendor, model: 1, serial: 1, name: name), ddc: rig.channel)
        let model = DisplayModel(display: display, name: name, software: .identity, app: nil)
        model.probeRetryDelay = { _ in 0.01 }
        return model
    }

    private func until(_ condition: () -> Bool) async {
        for _ in 0..<500 where !condition() { try? await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func aHealthyMonitorGetsItsControls() async {
        let model = model(Rig())
        await model.probe()
        #expect(model.link == .hardware)
        #expect(model.launchState?[.brightness] == 50)
        #expect(model.message == nil)
    }

    /// Null messages at first, then values: nothing may be left out, least of all from `launchState`.
    @Test func aMonitorThatWakesSlowlyKeepsEverySetting() async {
        for silentFor in [0.05, 1, 2, 4, 7, 10] {
            let rig = Rig()
            let ready = rig.clock.now() + UInt64(silentFor * 1e9)
            let clock = rig.clock
            rig.monitor.behave { clock.now() < ready ? FakeMonitor.null($0) : FakeMonitor.healthy($0) }
            let model = model(rig)
            model.probeRetryDelay = { clock.advance(seconds: 5 * pow(2, Double($0))); return 0.01 }
            await model.probe()
            await until { model.link == .hardware }
            #expect(model.link == .hardware, "silent for \(silentFor) s")
            for code in DisplayModel.liveCodes where model.capabilities?.supports(code) == true {
                #expect(model.readings[code] != nil, "\(code), silent for \(silentFor) s")
            }
            #expect(model.launchState?[.brightness] == 50)
        }
    }

    @Test func aMonitorThatOnlySendsNullsIsLeftAlone() async {
        let rig = Rig(FakeMonitor.null)
        let model = model(rig)
        await model.probe()
        await until { model.message != nil }
        #expect(model.link == .softwareOnly)
        #expect(model.launchState == nil)
        #expect(model.message?.isProblem == true)
        #expect(rig.monitor.writes.count <= 30)
    }

    /// The M1's HDMI port: every transfer is refused, and the same monitor answered over USB-C before.
    @Test func aCableWithoutDDCIsNotAFrozenMonitor() async {
        let rig = Rig()
        _ = try? rig.channel.readVCP(.brightness)
        rig.monitor.failWrites(.transport(-1))
        let hdmi = rig.reconnected()
        let model = DisplayModel(display: .init(id: 0xFFFF_FF00, identity: .init(vendor: 1, model: 1, serial: 1, name: "Edge"), ddc: hdmi),
                                 name: "Edge", software: .identity, app: nil)
        model.probeRetryDelay = { _ in 0.01 }
        await model.probe()
        await until { hdmi.restRemaining != nil }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(hdmi.restRemaining != nil)
        #expect(model.link == .softwareOnly)
        #expect(model.message == nil)
    }

    @Test func aFrozenMonitorIsReportedAndNotRetried() async {
        let rig = Rig()
        let model = model(rig)
        await model.probe()
        rig.monitor.behave { _ in [0x7C, 0x84, 0x03, 0x3A, 0xB5, 0xFF, 0x9D, 0x37, 0xB3, 0x63, 0x23] }
        await model.refresh()
        #expect(model.link == .softwareOnly)
        #expect(model.message?.isProblem == true)
        rig.monitor.clear()
        try? await Task.sleep(for: .milliseconds(100))
        await model.refresh()
        #expect(rig.monitor.log.isEmpty)
    }

    /// Without its capabilities a ProArt has no controls, so that read is tried again.
    @Test func aProArtIsNotShownWithoutItsCapabilities() async {
        let rig = Rig()
        let failures = FakeClock(), start = failures.now()
        rig.monitor.behave { request in
            guard request[1] == 0xF3 else { return FakeMonitor.healthy(request) }
            failures.sleep(nanoseconds: 1)
            return failures.now() - start <= 3 ? FakeMonitor.null(request) : FakeMonitor.healthy(request)
        }
        let model = model(rig, name: "PA27USD", vendor: 0x06b3)
        await model.probe()
        #expect(model.link == .softwareOnly)
        await until { model.link == .hardware }
        #expect(model.link == .hardware && model.capabilities != nil)
    }

    @Test func sleepDisablesTheControlsWithoutAMessage() async {
        let rig = Rig()
        let model = model(rig)
        await model.probe()
        model.set(.brightness, 60)
        rig.channel.drain()
        model.suspend()
        #expect(model.link == .probing && !model.canWrite)
        try? await Task.sleep(for: .milliseconds(1200))
        #expect(model.message == nil)
        rig.monitor.clear()
        model.set(.brightness, 70)
        rig.channel.drain()
        #expect(rig.monitor.log.isEmpty)
    }
}
