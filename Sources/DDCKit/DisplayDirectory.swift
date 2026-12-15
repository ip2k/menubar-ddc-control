import CoreGraphics
import Foundation

/// An external display, and its DDC channel when the connection carries one.
public struct ExternalDisplay: Identifiable, Sendable {
    public let id: CGDirectDisplayID
    public let identity: EDIDIdentity
    /// Present when an I2C service was found for this display. It may still not answer
    /// (the M1-generation built-in HDMI port rejects every transfer), so probe before trusting it.
    public let ddc: DDCChannel?

    var sharesIdentity = false

    public var name: String { identity.name ?? "Display \(id)" }
    public var isXeneonEdge: Bool { identity.name?.uppercased().contains("XENEON EDGE") == true }

    /// Distinguish ambiguous CG displays in the picker even though their DDC channels are unavailable.
    public var persistentKey: String {
        let key = "\(identity.vendor)-\(identity.model)-\(identity.serial)"
        return sharesIdentity ? "\(key)-connection-\(id)" : key
    }
}

public enum DisplayDirectory {
    /// Changes when a display or its connection does. Reads only the registry, nothing from the monitors.
    public static func connections() -> Set<UInt64> {
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return [] }
        return IOAV.serviceIDs().union(ids.prefix(Int(count)).map(UInt64.init))
    }

    /// The online external displays, Xeneon Edge first.
    public static func externalDisplays() -> [ExternalDisplay] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }

        let services = IOAV.externalServices().compactMap { entry in
            EDIDIdentity(edid: entry.edid).map { (identity: $0, service: entry.service) }
        }

        let externalIDs = Array(ids.prefix(Int(count)).filter { CGDisplayIsBuiltin($0) == 0 })
        let screens = externalIDs.map { EDIDIdentity(vendor: CGDisplayVendorNumber($0), model: CGDisplayModelNumber($0),
                                             serial: CGDisplaySerialNumber($0), name: nil) }
        let identities = services.map(\.identity)
        let displays = zip(externalIDs, screens).map { id, screen -> ExternalDisplay in
            guard let index = serviceIndex(for: screen, screens: screens, services: identities) else {
                let duplicate = screens.filter { $0 == screen }.count > 1
                return ExternalDisplay(id: id, identity: screen, ddc: nil, sharesIdentity: duplicate)
            }
            let match = services[index]
            return ExternalDisplay(id: id, identity: match.identity, ddc: DDCChannel(service: match.service, identity: match.identity, label: "\(id)"))
        }
        return displays.sorted { $0.isXeneonEdge && !$1.isXeneonEdge }
    }
    /// Prefer an unambiguous serial match. Some adapters expose different serials in EDID
    /// and CoreGraphics, so allow a model-only match when both sides have exactly one.
    static func serviceIndex(for screen: EDIDIdentity, screens: [EDIDIdentity], services: [EDIDIdentity]) -> Int? {
        let sameModel: (EDIDIdentity) -> Bool = { $0.vendor == screen.vendor && $0.model == screen.model }
        let panels = screens.filter(sameModel)
        let candidates = services.indices.filter { sameModel(services[$0]) }
        let exact = candidates.filter { services[$0].serial == screen.serial }
        if exact.count == 1, panels.filter({ $0.serial == screen.serial }).count == 1 { return exact[0] }
        return panels.count == 1 && candidates.count == 1 ? candidates[0] : nil
    }

}

/// Behaviour of specific monitors that their capabilities strings don't reveal.
public struct DisplayQuirks: Sendable {
    /// Acknowledges RGB gain writes over DDC/CI but keeps the old values.
    public var ignoresGainWrites = false
    /// Selecting a factory preset resets the User preset's gains; 0x08 restores them.
    public var leavingUserPresetResetsGains = false

    public static func of(_ identity: EDIDIdentity) -> DisplayQuirks {
        var quirks = DisplayQuirks()
        // CORSAIR XENEON EDGE ("CRX", product 0xED00), verified 2026-09-25.
        if identity.manufacturerID == "CRX", identity.model == 0xED00 {
            quirks.ignoresGainWrites = true
            quirks.leavingUserPresetResetsGains = true
        }
        return quirks
    }
}

extension ExternalDisplay {
    public var quirks: DisplayQuirks { .of(identity) }
}
