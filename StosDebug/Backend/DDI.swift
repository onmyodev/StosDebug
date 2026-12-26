//
//  DDI.swift
//  StosDebug
//
//  Persistent Developer Disk Image support, following StikDebug's
//  DeveloperDiskImageService / mountDDI implementation:
//
//  * the DDI variant is chosen from the connected device's ProductType and
//    ProductVersion (personalized up to iOS 26.3, cryptex on iOS 26.4+);
//  * the files are downloaded once into Documents/DDI/<variant>/ and reused on
//    later launches and tunnel connections;
//  * mounting picks the personalized image mounter path or cryptexd install
//    path for that variant.
//
//  The downloaded files persist across launches; after every tunnel connection
//  DeviceManager checks the device state and mounts again only when needed.
//

import Foundation

nonisolated enum DDIVariant: String, CaseIterable {
    case iOSPersonalized = "Xcode_iOS_DDI_Personalized"
    case iOSCryptex = "Xcode_iOS_DDI_Cryptex"

    init(productType: String, majorVersion: Int, minorVersion: Int) throws {
        guard ["iPhone", "iPad", "iPod"].contains(where: { productType.hasPrefix($0) }) else {
            throw DDIDownloadError.unsupportedDevice
        }
        let usesCryptex = majorVersion > 26 || (majorVersion == 26 && minorVersion >= 4)
        self = usesCryptex ? .iOSCryptex : .iOSPersonalized
    }

    var usesCryptex: Bool { self == .iOSCryptex }

    /// Files and the names they are stored under. These names also match what
    /// `cryptex1_assets_load` / the personalized image mounter expect.
    var files: [(name: String, filename: String)] {
        let common = [
            ("Build Manifest", "BuildManifest.plist"),
            ("Image", "Image.dmg"),
            ("TrustCache", "Image.dmg.trustcache")
        ]
        return usesCryptex
            ? common + [
                ("Cryptex Info", "Image.dmg.cryptex_info"),
                ("Root Hash", "Image.dmg.root_hash")
            ]
            : common
    }

    var downloadBaseURL: URL {
        URL(string: "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/\(rawValue)/")!
    }
}

nonisolated enum DDIDownloadError: LocalizedError {
    case unsupportedDevice
    case invalidDeviceVersion
    case invalidProductType
    case invalidResponse
    case badStatus(Int)
    case missingFile(String)
    case tunnelNotConnected
    case invalidCryptexAssets

    var errorDescription: String? {
        switch self {
        case .unsupportedDevice:
            return L10n.string("This device type does not have a supported developer disk image.")
        case .invalidDeviceVersion:
            return L10n.string("Could not determine the target device's OS version.")
        case .invalidProductType:
            return L10n.string("Could not determine the target device's product type.")
        case .invalidResponse:
            return L10n.string("The DDI server returned an invalid response.")
        case .badStatus(let statusCode):
            return L10n.format("The DDI server returned HTTP %@.", String(statusCode))
        case .missingFile(let name):
            return L10n.format("The cached DDI is missing %@.", name)
        case .tunnelNotConnected:
            return L10n.string("Tunnel is not connected.")
        case .invalidCryptexAssets:
            return L10n.string("DDI cryptex assets were not loaded.")
        }
    }
}

/// Stores downloaded DDI files under Documents/DDI/<variant>/ and reuses them
/// on every later launch and tunnel connection.
actor DeveloperDiskImageStore {
    static let shared = DeveloperDiskImageStore()

    private let fileManager = FileManager.default
    private var downloads: [DDIVariant: Task<URL, Error>] = [:]

    private var rootURL: URL {
        URL.documentsDirectory.appendingPathComponent("DDI", isDirectory: true)
    }

    func directory(for variant: DDIVariant) -> URL {
        rootURL.appendingPathComponent(variant.rawValue, isDirectory: true)
    }

    /// Returns a directory containing every file for `variant`, downloading
    /// only the files that are not already cached.
    func withFiles(for variant: DDIVariant) async throws -> URL {
        if let ongoing = downloads[variant] {
            return try await ongoing.value
        }

        let task = Task { [variant] in
            try await self.downloadMissingFiles(for: variant)
        }
        downloads[variant] = task
        defer { downloads[variant] = nil }
        return try await task.value
    }

    private func downloadMissingFiles(for variant: DDIVariant) async throws -> URL {
        let directory = directory(for: variant)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let files = variant.files
        for (index, file) in files.enumerated() {
            let destination = directory.appendingPathComponent(file.filename)
            if fileManager.fileExists(atPath: destination.path) {
                continue
            }

            ConnectionLog.log("DDI: downloading \(file.name) (\(index + 1)/\(files.count)) for \(variant.rawValue)…")
            var request = URLRequest(url: variant.downloadBaseURL.appendingPathComponent(file.filename))
            request.timeoutInterval = 180
            let (temporaryURL, response) = try await URLSession.shared.download(for: request)
            defer { try? fileManager.removeItem(at: temporaryURL) }

            guard let httpResponse = response as? HTTPURLResponse else {
                throw DDIDownloadError.invalidResponse
            }
            guard (200..<300).contains(httpResponse.statusCode) else {
                throw DDIDownloadError.badStatus(httpResponse.statusCode)
            }
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.moveItem(at: temporaryURL, to: destination)
        }

        ConnectionLog.log("DDI: files for \(variant.rawValue) are cached in Documents/DDI.")
        return directory
    }
}

/// FFI wrappers for choosing, checking and mounting the right DDI variant.
/// These are nonisolated so DeviceManager can run them off the main actor.
nonisolated enum DDIBridge {
    static func resolveVariant(adapter: AdapterHandle, handshake: RsdHandshakeHandle) throws -> DDIVariant {
        var lockdowndClient: LockdowndClientHandle?
        if let error = lockdownd_connect_rsd(adapter, handshake, &lockdowndClient) {
            throw consume(error, fallback: L10n.string("Failed to connect to lockdownd"))
        }
        guard let lockdowndClient else {
            throw DDIDownloadError.tunnelNotConnected
        }
        defer { lockdownd_client_free(lockdowndClient) }

        func stringValue(for key: String) throws -> String? {
            var value: plist_t?
            if let error = lockdownd_get_value(lockdowndClient, key, nil, &value) {
                throw consume(error, fallback: L10n.format("Failed to query %@", key))
            }
            defer { if let value { plist_free(value) } }
            guard let value else { return nil }

            var cString: UnsafeMutablePointer<CChar>?
            plist_get_string_val(value, &cString)
            defer { if let cString { free(cString) } }
            return cString.map { String(cString: $0) }
        }

        guard let productType = try stringValue(for: "ProductType") else {
            throw DDIDownloadError.invalidProductType
        }
        guard let versionString = try stringValue(for: "ProductVersion") else {
            throw DDIDownloadError.invalidDeviceVersion
        }
        let components = versionString.split(separator: ".", omittingEmptySubsequences: false)
        guard let major = components.first.flatMap({ Int($0) }) else {
            throw DDIDownloadError.invalidDeviceVersion
        }
        let minor = components.count > 1 ? (Int(components[1]) ?? 0) : 0
        return try DDIVariant(productType: productType, majorVersion: major, minorVersion: minor)
    }

    static func isMounted(
        variant: DDIVariant,
        adapter: AdapterHandle,
        handshake: RsdHandshakeHandle
    ) throws -> Bool {
        var cryptexQuerySucceeded = false
        var cryptexQueryError: Error?

        if variant.usesCryptex {
            var installed: UnsafeMutablePointer<InstalledCryptexC>?
            defer { cryptexd_free_installed_cryptex(installed) }
            if let error = cryptexd_installed_ddi(adapter, handshake, &installed) {
                cryptexQueryError = consume(error, fallback: L10n.string("Failed to query installed DDI cryptex"))
            } else {
                cryptexQuerySucceeded = true
                if installed != nil {
                    return true
                }
            }
        }

        do {
            var mounterClient: ImageMounterHandle?
            if let error = image_mounter_connect_rsd(adapter, handshake, &mounterClient) {
                throw consume(error, fallback: L10n.string("Failed to connect to image mounter"))
            }
            guard let mounterClient else {
                throw DDIDownloadError.tunnelNotConnected
            }
            defer { image_mounter_free(mounterClient) }

            var devices: UnsafeMutablePointer<plist_t?>?
            var deviceCount: size_t = 0
            if let error = image_mounter_copy_devices(mounterClient, &devices, &deviceCount) {
                let nsError = consume(error, fallback: L10n.string("Failed to fetch mounted devices"))
                // The image mounter reports GetProhibited / ImageNotMounted when
                // there is no personalized image; that is a normal "not mounted".
                if nsError.code == 14 || nsError.code == 29 {
                    return false
                }
                throw nsError
            }

            defer {
                if let devices {
                    for index in 0..<deviceCount {
                        plist_free(devices[index])
                    }
                    idevice_data_free(
                        UnsafeMutableRawPointer(devices).assumingMemoryBound(to: UInt8.self),
                        UInt(deviceCount * MemoryLayout<plist_t?>.stride)
                    )
                }
            }

            if deviceCount > 0 {
                return true
            }
            return false
        } catch {
            if cryptexQuerySucceeded {
                return false
            }
            throw cryptexQueryError ?? error
        }
    }

    static func mount(
        variant: DDIVariant,
        directory: URL,
        adapter: AdapterHandle,
        handshake: RsdHandshakeHandle
    ) throws {
        switch variant {
        case .iOSCryptex:
            try installCryptexDDI(from: directory, adapter: adapter, handshake: handshake)
        case .iOSPersonalized:
            try mountPersonalizedDDI(from: directory, adapter: adapter, handshake: handshake)
        }
    }

    private static func installCryptexDDI(
        from directory: URL,
        adapter: AdapterHandle,
        handshake: RsdHandshakeHandle
    ) throws {
        var assets: OpaquePointer?
        if let error = cryptex1_assets_load(directory.path, &assets) {
            throw consume(error, fallback: L10n.string("Failed to load DDI cryptex assets"))
        }
        guard let assets else {
            throw DDIDownloadError.invalidCryptexAssets
        }
        defer { cryptex1_assets_free(assets) }

        if let error = cryptexd_install_ddi(adapter, handshake, assets, nil) {
            throw consume(error, fallback: L10n.string("Failed to install DDI cryptex"))
        }
    }

    private static func mountPersonalizedDDI(
        from directory: URL,
        adapter: AdapterHandle,
        handshake: RsdHandshakeHandle
    ) throws {
        let imageURL = directory.appendingPathComponent("Image.dmg")
        let trustcacheURL = directory.appendingPathComponent("Image.dmg.trustcache")
        let manifestURL = directory.appendingPathComponent("BuildManifest.plist")

        for url in [imageURL, trustcacheURL, manifestURL] {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw DDIDownloadError.missingFile(url.lastPathComponent)
            }
        }

        let imageData = try Data(contentsOf: imageURL, options: .mappedIfSafe)
        let trustcacheData = try Data(contentsOf: trustcacheURL, options: .mappedIfSafe)
        let manifestData = try Data(contentsOf: manifestURL, options: .mappedIfSafe)
        let uniqueChipID = try readUniqueChipID(adapter: adapter, handshake: handshake)

        var mounterClient: ImageMounterHandle?
        if let error = image_mounter_connect_rsd(adapter, handshake, &mounterClient) {
            throw consume(error, fallback: L10n.string("Failed to connect to image mounter"))
        }
        guard let mounterClient else {
            throw DDIDownloadError.tunnelNotConnected
        }
        defer { image_mounter_free(mounterClient) }

        let mountError = imageData.withUnsafeBytes { imageBuffer in
            trustcacheData.withUnsafeBytes { trustcacheBuffer in
                manifestData.withUnsafeBytes { manifestBuffer in
                    image_mounter_mount_personalized_rsd(
                        mounterClient,
                        adapter,
                        handshake,
                        imageBuffer.bindMemory(to: UInt8.self).baseAddress,
                        imageData.count,
                        trustcacheBuffer.bindMemory(to: UInt8.self).baseAddress,
                        trustcacheData.count,
                        manifestBuffer.bindMemory(to: UInt8.self).baseAddress,
                        manifestData.count,
                        nil,
                        uniqueChipID
                    )
                }
            }
        }

        if let mountError {
            throw consume(mountError, fallback: L10n.string("Failed to mount personalized DDI"))
        }
    }

    private static func readUniqueChipID(
        adapter: AdapterHandle,
        handshake: RsdHandshakeHandle
    ) throws -> UInt64 {
        var lockdowndClient: LockdowndClientHandle?
        if let error = lockdownd_connect_rsd(adapter, handshake, &lockdowndClient) {
            throw consume(error, fallback: L10n.string("Failed to connect to lockdownd"))
        }
        guard let lockdowndClient else {
            throw DDIDownloadError.tunnelNotConnected
        }
        defer { lockdownd_client_free(lockdowndClient) }

        var uniqueChipIDPlist: plist_t?
        if let error = lockdownd_get_value(lockdowndClient, "UniqueChipID", nil, &uniqueChipIDPlist) {
            throw consume(error, fallback: L10n.string("Failed to query UniqueChipID"))
        }
        defer { if let uniqueChipIDPlist { plist_free(uniqueChipIDPlist) } }

        var uniqueChipID: UInt64 = 0
        if let uniqueChipIDPlist {
            plist_get_uint_val(uniqueChipIDPlist, &uniqueChipID)
        }
        return uniqueChipID
    }

    private static func consume(
        _ error: UnsafeMutablePointer<IdeviceFfiError>,
        fallback: String
    ) -> NSError {
        let code = Int(error.pointee.code)
        let rawMessage = error.pointee.message.map { String(cString: $0) } ?? fallback
        idevice_error_free(error)
        let message = rawMessage
            .replacingOccurrences(of: "\\n", with: "\n")
            .replacingOccurrences(of: "\\\"", with: "\"")
        return NSError(
            domain: "StosDebug.DDI",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: "\(fallback): \(message)"]
        )
    }
}
