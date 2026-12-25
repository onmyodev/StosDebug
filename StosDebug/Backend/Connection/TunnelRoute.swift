//
//  TunnelRoute.swift
//  StosDebug
//

import Foundation

/// How the current adapter/handshake reached this iPhone's services.
nonisolated enum TunnelRoute: Equatable {
    /// Reached lockdownd directly (IPv4-mapped IPv6 + IPV6_BOUND_IF=lo0) and
    /// built the RSD adapter through CoreDeviceProxy. No loopback VPN involved.
    case directNoVPN
    /// Reached the Remote Pairing listener at 10.7.0.1:49152 through a loopback
    /// VPN such as LocalDevVPN (the original StosDebug route).
    case localDevVPN

    var displayName: String {
        switch self {
        case .directNoVPN: return L10n.string("Direct (No VPN)")
        case .localDevVPN: return "LocalDevVPN"
        }
    }
}
