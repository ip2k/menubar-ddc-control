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
        // And stays alone: the retries are over.
        let sent = rig.monitor.writes.count
        try? await Task.sleep(for: .milliseconds(150))
        #expect(rig.monitor.writes.count == sent && sent <= 40)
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
        #expect(model.link == .probing && !model.canWrite && rig.channel.isClosed)
        try? await Task.sleep(for: .milliseconds(1200))
        #expect(model.message == nil)
        rig.monitor.clear()
        model.set(.brightness, 70)
        rig.channel.drain()
        #expect(rig.monitor.log.isEmpty)
    }

    /// Whatever one code does, the others stay usable, at launch and after a reconnect.
    @Test func oneOddSettingDoesNotCostTheOthers() async {
        for odd in [FakeMonitor.null, FakeMonitor.garbage] {
            for code in [VCPCode.brightness, .colorTemperatureIncrement, .contrast, .vcpVersion] {
                let rig = Rig { $0[1] == 0x01 && $0[2] == code.rawValue ? odd($0) : FakeMonitor.healthy($0) }
                let model = model(rig)
                await model.probe()
                for round in 0..<3 {
                    await until { model.link == .hardware }
                    #expect(model.link == .hardware && model.canWrite && model.capabilities != nil, "\(code), round \(round)")
                    #expect(model.message == nil)
                    let channel = rig.reconnected()
                    channel.reconnect()
                    model.replace(display: .init(id: 0xFFFF_FF00, identity: model.display.identity, ddc: channel))
                    await model.probe()
                }
            }
        }
    }

    /// No capabilities string, and invalid replies instead of "unsupported" for what it lacks.
    @Test func aSimpleMonitorIsNotTakenForAFrozenOne() async {
        let has: Set<UInt8> = [0x10, 0x12]
        let rig = Rig { $0[1] == 0x01 && has.contains($0[2]) ? FakeMonitor.healthy($0) : [UInt8](repeating: 0, count: 11) }
        let model = model(rig)
        await model.probe()
        for _ in 0..<3 { await model.refresh() }
        #expect(model.link == .hardware && model.canWrite && model.message == nil)
        #expect(model.launchState?.values.count == 2)
        #expect(rig.channel.restRemaining == nil)
    }

    @Test func aBrieflySilentSettingIsStillInTheLaunchState() async {
        let count = FakeClock(), start = count.now()
        let rig = Rig { request in
            guard request[1] == 0x01, request[2] == 0x12 else { return FakeMonitor.healthy(request) }
            count.sleep(nanoseconds: 1)
            return count.now() - start <= 3 ? FakeMonitor.null(request) : FakeMonitor.healthy(request)
        }
        let model = model(rig)
        await model.probe()
        #expect(model.launchState?[.contrast] == 50)
    }

    @Test func aNullOnlyRefreshKeepsTheControls() async {
        let rig = Rig()
        let model = model(rig)
        await model.probe()
        let before = model.readings.count
        rig.monitor.behave(FakeMonitor.null)
        await model.refresh()
        #expect(model.readings.count == before && before > 0)
    }

    @Test func movingAFrozenMonitorToAnotherCableClearsTheWarning() async {
        let rig = Rig()
        let model = model(rig)
        await model.probe()
        rig.monitor.behave { _ in [0x7C, 0x84, 0x03, 0x3A] }
        await model.refresh()
        #expect(model.message?.isProblem == true)
        rig.monitor.failWrites(.transport(-1))
        let hdmi = rig.reconnected()
        hdmi.reconnect()
        model.replace(display: .init(id: 0xFFFF_FF00, identity: model.display.identity, ddc: hdmi))
        await model.probe()
        #expect(model.link == .softwareOnly && model.message == nil)
    }

    /// The displays sleep after any number of exchanges into the first read.
    @Test func sleepDuringAProbeLeavesItUndecided() async {
        // One question, five capabilities requests, then brightness and contrast.
        for exchanges in 1...8 {
            let count = FakeClock(), start = count.now()
            let rig = Rig()
            let channel = rig.channel
            rig.monitor.behave { request in
                count.sleep(nanoseconds: 1)
                if count.now() - start == UInt64(exchanges) { channel.invalidate() }
                return FakeMonitor.healthy(request)
            }
            let model = model(rig)
            await model.probe()
            #expect(!model.canWrite && model.message == nil, "after \(exchanges)")
        }
    }

    @Test func sleepDuringALongReadClosesTheConnectionAfterwards() async {
        let rig = Rig()
        let model = model(rig)
        await model.probe()
        rig.monitor.clear()
        model.readAllValues()
        #expect(model.isBusy)
        model.suspend()
        await until { !model.isBusy }
        #expect(rig.channel.isClosed && model.link == .probing && !model.canWrite)
        // The refresh that normally follows was skipped.
        #expect(rig.monitor.writes.filter { $0 == DDCProtocol.getVCP(.brightness) }.count == 1)
    }

    /// The new preset brings its own brightness, which is not the monitor ignoring the slider.
    @Test func aPresetChangeDoesNotDisableTheSliderUsedJustBefore() async {
        let rig = Rig()
        rig.monitor.behave { request in
            if request[1] == 0xF3 {
                let caps = Array("(vcp(10 12 14(05 06)))".utf8), offset = Int(request[2]) << 8 | Int(request[3])
                return FakeMonitor.reply([0xE3, request[2], request[3]] + caps.dropFirst(offset).prefix(32))
            }
            return FakeMonitor.healthy(request)
        }
        let model = model(rig)
        await model.probe()
        model.set(.brightness, 60)
        model.set(.colorPreset, 6)
        try? await Task.sleep(for: .milliseconds(1800))
        #expect(!model.ignoredCodes.contains(.brightness))
    }

    /// The value was never sent, so the monitor did not ignore it.
    @Test func aValueThatWasNotSentDoesNotDisableTheSlider() async {
        let rig = Rig()
        let model = model(rig)
        await model.probe()
        for value in 1...5 { model.set(.brightness, value); rig.channel.drain() }
        rig.monitor.behave(FakeMonitor.null)
        model.set(.brightness, 60)
        rig.channel.drain()
        rig.monitor.behave(FakeMonitor.healthy)
        try? await Task.sleep(for: .milliseconds(1500))
        #expect(!model.ignoredCodes.contains(.brightness) && model.canWrite)
        #expect(model.readings[.brightness]?.current == 50)
        #expect(model.message?.isProblem == true)
    }
}
