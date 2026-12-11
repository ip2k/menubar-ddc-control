import Testing
@testable import DDCKit

@Suite struct ProArtTests {
    let identity = EDIDIdentity(vendor: 0x06b3, model: 1, serial: 1, name: "PA32QCV")
    let capabilities = Capabilities(parsing: "(vcp(04 10 60(0F 11 15) 72 D6(01 04 05) E3(09 14) EB(00 01) F5 FB(01 02 03 04) FD(1A04)))")

    @Test func scalerRevisionIsReadOnlyAndModelSpecific() throws {
        let caps = Capabilities(parsing: "(vcp(FF))")
        let panel = EDIDIdentity(vendor: 0x06b3, model: 1, serial: 0, name: "PA27USD")
        let profile = try #require(ProArtProfile(identity: panel, capabilities: caps))
        let code = try #require(profile.firmwareCode)
        let reading = VCPReading(current: 48, maximum: 101)
        #expect(code == VCPCode(0xff))
        #expect(profile.scalerVersion(reading) == "MCM101")
        #expect(profile.scalerVersion(nil) == nil)
        #expect(profile.scalerVersion(.init(current: 101, maximum: 0)) == nil)
        #expect(profile.scalerVersion(.init(current: 0, maximum: 65535)) == nil)
        #expect(!profile.settings.contains(code))
        #expect(ProArtProfile(identity: identity)?.scalerVersion(reading) == nil)
    }

    @Test func physicalDisplayMatchMustBeUnambiguous() {
        let a = identity
        var b = a
        b.serial += 1
        #expect(DisplayDirectory.serviceIndex(for: a, screens: [a, a], services: [a, a]) == nil)
        #expect(DisplayDirectory.serviceIndex(for: a, screens: [a, b], services: [a, a]) == nil)
        #expect(DisplayDirectory.serviceIndex(for: a, screens: [a, b], services: [b, a]) == 1)
        #expect(DisplayDirectory.serviceIndex(for: a, screens: [a], services: [b]) == 0)
    }

    @Test func powerRestoreRequiresAnAdvertisedState() throws {
        let code = VCPCode(0xd6)
        for list in ["D6", "D6(05 FF)"] {
            let profile = try #require(ProArtProfile(identity: identity, capabilities: Capabilities(parsing: "(vcp(\(list)))")))
            #expect(profile.choices(code) == [])
            #expect(!profile.accepts(code, value: 5, reading: .init(current: 1, maximum: 5)))
        }
    }

    @Test func fieldEditsPreserveCompanionBitsFromTheLiveRead() throws {
        let profile = try #require(ProArtProfile(identity: identity, capabilities: capabilities))
        let flags = VCPReading(current: 0x1004, maximum: 0x1900)
        #expect(profile.fieldValue(VCPCode(0xfd), mask: 0x0800, bits: 0x0800, reading: flags) == 0x1804)
        #expect(profile.fieldValue(VCPCode(0xfd), mask: 0x2000, bits: 0, reading: flags) == nil)
        let pair = VCPReading(current: 0x1511, maximum: 0xffff)
        #expect(profile.fieldValue(VCPCode(0xf5), mask: 0xff, bits: 0x0f, reading: pair) == 0x150f)
        #expect(profile.fieldValue(VCPCode(0xf5), mask: 0xffff, bits: 0, reading: pair) == nil)
    }

    @Test func knownTargetsAndCommandsOnly() throws {
        let profile = try #require(ProArtProfile(identity: identity, capabilities: capabilities))
        #expect(ProArtProfile(identity: .init(vendor: 0, model: 1, serial: 1, name: "PA32QCV")) == nil)
        #expect(!profile.settings.contains(VCPCode(0xeb)))
        #expect(!profile.settings.contains(.restoreFactoryDefaults))
        #expect(OSDCommand.allCases.map(\.rawValue) == Array(0...7))
        #expect(DDCProtocol.setVCP(VCPCode(0xeb), OSDCommand.exit.rawValue) == [0x84, 3, 0xeb, 0, 0, 0x53])
        #expect(profile.choices(VCPCode(0xd6)) == [1, 4])
    }

    @Test func verifiedWritesRespectRegisterEncoding() throws {
        let profile = try #require(ProArtProfile(identity: identity, capabilities: capabilities))
        let mode = VCPCode(0xe3), flags = VCPCode(0xfd), input = VCPCode(0x60)
        var device: [VCPCode: VCPReading] = [mode: .init(current: 0x14ff, maximum: 0x17ff),
            flags: .init(current: 4, maximum: 0x1a04), input: .init(current: 0x11, maximum: 0x14)]
        var writes: [VCPCode] = []
        let state = DisplayState(values: [0xe3: 0x09ff, 0xfd: 0x1800, 0x60: 0x15, 0xeb: 7])
        let report = profile.restore(state, read: { try #require(device[$0]) }, write: { code, value in
            writes.append(code)
            device[code]?.current = code == mode ? value | 0xff : value
        })
        #expect(writes == [mode, flags, input])
        #expect(device[flags]?.current == 0x1804)
        #expect(report.mismatches.map(\.code) == [VCPCode(0xeb)])
    }

    @Test func proArtPresetUsesE3EvenWhenDCIsAdvertised() throws {
        let caps = Capabilities(parsing: "(vcp(DC(26) E3(09 0F 10 14)))")
        let profile = try #require(ProArtProfile(identity: identity, capabilities: caps))
        #expect(profile.preset == VCPCode(0xe3))
        #expect(profile.settingValue(profile.preset, raw: 0x0f02) == 0x0f02)
        #expect(profile.settingValue(profile.preset, raw: 0x09ff) == 0x0900)
        #expect(profile.choices(profile.preset)?.contains(0x1001) == true)
        #expect(profile.choices(profile.preset)?.contains(0x1303) == false)
    }

    @Test func refusedOrUnreadableSettingsCannotReportSuccessfulRestore() throws {
        let profile = try #require(ProArtProfile(identity: identity, capabilities: capabilities))
        var attempted = false
        let report = profile.restore(.init(values: [0x10: 20, 0x60: 0xfe]), read: { code in
            if code == .brightness { throw DDCError.noReply }
            return VCPReading(current: 17, maximum: 20)
        }, write: { _, _ in attempted = true })
        #expect(!attempted)
        #expect(report.mismatches.count == 2)
    }
}
