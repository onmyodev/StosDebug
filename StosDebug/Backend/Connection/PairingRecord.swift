//
//  PairingRecord.swift
//  StosDebug
//
//  Detects which pairing record formats a pairing file contains so StosDebug
//  can pick the right transport:
//
//  * A classic lockdown record (certificates + HostID/SystemBUID) can open a
//    lockdownd session directly. That is what the VPN-free path needs.
//  * A Remote Pairing (rppairing) record (Ed25519 keys + identifier) is what
//    the RSD tunnel at 10.7.0.1:49152 needs and therefore still requires
//    LocalDevVPN on-device.
//
//  Combined files (for example iLoader's exported pairing file) contain both
//  and are accepted by either route.
//

import Foundation

/// The pairing record formats used by idevice-ffi.
nonisolated enum PairingRecordFormat: String, CaseIterable {
    /// Classic lockdown pairing record: certificates and host identifiers.
    case lockdown
    /// Remote Pairing (rppairing) record: Ed25519 keys and an identifier.
    case remotePairing

    /// Name used when explaining a connection failure to the user.
    var displayName: String {
        switch self {
        case .lockdown: return L10n.string("Direct (no VPN)")
        case .remotePairing: return "LocalDevVPN"
        }
    }
}

nonisolated enum PairingRecordError: LocalizedError {
    case unreadable(URL, Error)
    case notAPlist(URL)
    case unrecognized(URL)

    var errorDescription: String? {
        switch self {
        case .unreadable(let url, let error):
            return L10n.format("Unable to read %@: %@", url.lastPathComponent, error.localizedDescription)
        case .notAPlist(let url):
            return L10n.format("%@ is not a property list pairing record.", url.lastPathComponent)
        case .unrecognized(let url):
            return L10n.format("%@ contains neither a classic lockdown record nor a Remote Pairing record. Import a pairing file created by idevice_pair, jitterbugpair or a tool that exports a combined pairing file.", url.lastPathComponent)
        }
    }
}

/// A pairing file parsed just far enough to know which routes it can feed.
///
/// The FFI readers ignore keys that belong to the other format, but each reader
/// requires its own fields. Filtering to the exact key set keeps combined files
/// working with both `idevice_pairing_file_from_bytes` and
/// `rp_pairing_file_from_bytes`.
nonisolated struct PairingRecord {
    let url: URL
    let plist: [String: Any]

    /// Keys that `idevice`'s `PairingFile` (lockdown) parser understands.
    ///
    /// `UDID` and `EscrowBag` are optional in idevice-ffi; the rest are
    /// required. The list mirrors `RawPairingFile` in idevice (PascalCase).
    static let lockdownKeys: Set<String> = [
        "DeviceCertificate",
        "HostPrivateKey",
        "HostCertificate",
        "RootPrivateKey",
        "RootCertificate",
        "SystemBUID",
        "HostID",
        "WiFiMACAddress",
        "UDID",
        "EscrowBag"
    ]

    static let lockdownRequiredKeys: Set<String> = [
        "DeviceCertificate",
        "HostPrivateKey",
        "HostCertificate",
        "RootPrivateKey",
        "RootCertificate",
        "SystemBUID",
        "HostID",
        "WiFiMACAddress"
    ]

    /// Keys that `idevice`'s `RpPairingFile` (Remote Pairing) parser understands.
    static let remotePairingKeys: Set<String> = [
        "public_key",
        "private_key",
        "identifier",
        "alt_irk"
    ]

    // MARK: - Loading

    static func load(from url: URL) throws -> PairingRecord {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw PairingRecordError.unreadable(url, error)
        }

        let object: Any
        do {
            object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw PairingRecordError.notAPlist(url)
        }

        guard let plist = object as? [String: Any] else {
            throw PairingRecordError.notAPlist(url)
        }

        let record = PairingRecord(url: url, plist: plist)
        guard !record.supportedFormats.isEmpty else {
            throw PairingRecordError.unrecognized(url)
        }
        return record
    }

    // MARK: - Capabilities

    /// Formats this file can be used with, ordered for display.
    var supportedFormats: [PairingRecordFormat] {
        var formats: [PairingRecordFormat] = []
        if supportsDirectNoVPN { formats.append(.lockdown) }
        if supportsRemotePairing { formats.append(.remotePairing) }
        return formats
    }

    /// Whether the file carries the classic lockdown credentials needed for
    /// the VPN-free direct route.
    var supportsDirectNoVPN: Bool {
        Self.lockdownRequiredKeys.allSatisfy { key in
            guard let value = plist[key] else { return false }
            switch key {
            case "SystemBUID", "HostID", "WiFiMACAddress":
                return value is String
            default:
                return value is Data
            }
        }
    }

    /// Whether the file carries the Remote Pairing credentials needed by
    /// `rp_pairing_file_from_bytes` / `tunnel_create_rppairing`.
    var supportsRemotePairing: Bool {
        guard let publicKey = plist["public_key"] as? Data,
              let privateKey = plist["private_key"] as? Data,
              let identifier = plist["identifier"] as? String,
              !identifier.isEmpty else {
            return false
        }
        return publicKey.count == 32 && privateKey.count == 32
    }

    /// Short human-readable description for Settings.
    var formatSummary: String {
        switch (supportsDirectNoVPN, supportsRemotePairing) {
        case (true, true):
            return L10n.string("Lockdown + Remote Pairing (VPN-free ready)")
        case (true, false):
            return L10n.string("Lockdown only (VPN-free ready)")
        case (false, true):
            return L10n.string("Remote Pairing only (requires LocalDevVPN)")
        case (false, false):
            return L10n.string("Unrecognized pairing file")
        }
    }

    // MARK: - Serialization for FFI

    /// A filtered plist containing only the keys the selected FFI parser reads.
    /// Combined pairing files work this way without either parser choking on
    /// the other format's fields.
    func data(for format: PairingRecordFormat) -> Data? {
        let allowed: Set<String>
        switch format {
        case .lockdown:
            allowed = Self.lockdownKeys
        case .remotePairing:
            allowed = Self.remotePairingKeys
        }
        let filtered = plist.filter { allowed.contains($0.key) }
        return try? PropertyListSerialization.data(
            fromPropertyList: filtered,
            format: .xml,
            options: 0
        )
    }
}
