import CryptoKit
import Darwin
import Foundation

private struct PackError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@main
struct LotusResourcePacker {
    static func main() async {
        do {
            let args = CommandLine.arguments
            guard args.count == 4, ["pack", "verify"].contains(args[1]) else {
                throw PackError(message: "Usage: pack_lotus_resources.sh [pack|verify] [source-directory]")
            }
            let source = URL(fileURLWithPath: args[2], isDirectory: true).resolvingSymlinksInPath()
            let bundle = URL(fileURLWithPath: args[3], isDirectory: true).standardizedFileURL
            let files = try sourceFiles(in: source)
            if args[1] == "pack" {
                try await pack(files, into: bundle)
            } else {
                try await verify(files, in: bundle)
                print("Verified \(files.count) resources.")
            }
        } catch {
            FileHandle.standardError.write(Data("Lotus resource pack: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func sourceFiles(in source: URL) throws -> [(path: String, url: URL)] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var traversalError: Error?
        guard let directory = FileManager.default.enumerator(at: source, includingPropertiesForKeys: Array(keys),
                                                              errorHandler: { _, error in
            traversalError = error
            return false
        }) else {
            throw PackError(message: "Could not open \(source.path)")
        }

        var files = [(path: String, url: URL)]()
        var paths = Set<String>()
        let prefix = source.path.hasSuffix("/") ? source.path : source.path + "/"
        for case let url as URL in directory {
            if url.lastPathComponent == ".DS_Store" { continue }
            let values = try url.resourceValues(forKeys: keys)
            guard values.isSymbolicLink != true, url.path.hasPrefix(prefix) else {
                throw PackError(message: "Unsupported resource path: \(url.path)")
            }
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true else {
                throw PackError(message: "Expected a regular file: \(url.path)")
            }
            let path = try LotusVinyasaResourceFormat.normalizeMatPath(String(url.path.dropFirst(prefix.count)))
            guard paths.insert(path).inserted else { throw PackError(message: "Duplicate resource path: \(path)") }
            files.append((path, url))
        }
        if let traversalError { throw traversalError }
        guard paths.contains("index.html") else { throw PackError(message: "Missing index.html in \(source.path)") }
        return files.sorted { $0.path < $1.path }
    }

    private static func pack(_ files: [(path: String, url: URL)], into bundle: URL) async throws {
        let manager = FileManager.default
        let staging = bundle.deletingLastPathComponent()
            .appendingPathComponent(".LotusResources-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }

        let salt = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.lotus.web-resources",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": "LotusResources",
            "CFBundlePackageType": "BNDL",
            "CFBundleVersion": String(LotusVinyasaResourceFormat.matFormatVersion),
            "LotusResourceVersion": LotusVinyasaResourceFormat.matFormatVersion,
            "LotusResourceSalt": salt
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: staging.appendingPathComponent("Info.plist"))
        let format = try LotusVinyasaResourceFormat(bundle: staging, masterKey: LotusVinyasaResourceKeys.matMasterKey)
        try manager.createDirectory(at: format.matPayloadURL, withIntermediateDirectories: false)
        var resources = [Int: [(path: String, url: URL, identity: Data)]]()
        for (path, url) in files {
            let route = try format.locateMatResource(for: path)
            resources[route.archive, default: []].append((path, url, route.identity))
        }
        for archive in format.matArchiveURLs.indices {
            try format.writeMatArchive(archive, resources: resources[archive, default: []])
        }
        try await verify(files, in: staging)
        if manager.fileExists(atPath: bundle.path) {
            // Atomically exchange the verified bundle with the previous version on the same volume.
            let result = renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, bundle.path, UInt32(RENAME_SWAP))
            guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } else {
            try manager.moveItem(at: staging, to: bundle)
        }
        print("Packed and verified \(files.count) resources in \(format.matArchiveURLs.count) files at \(bundle.path)")
    }

    private static func verify(_ files: [(path: String, url: URL)], in bundle: URL) async throws {
        let format = try LotusVinyasaResourceFormat(bundle: bundle, masterKey: LotusVinyasaResourceKeys.matMasterKey)
        let names = Set(format.matArchiveURLs.map(\.lastPathComponent))
        let actualNames = try FileManager.default.contentsOfDirectory(atPath: format.matPayloadURL.path)
        guard names == Set(actualNames) else {
            throw PackError(message: "Bundle payload does not match the source files.")
        }
        let store = LotusVinyasaResourceStore(format: format)
        var identities = [Int: Set<Data>]()
        for (path, url) in files {
            let route = try format.locateMatResource(for: path)
            guard identities[route.archive, default: []].insert(route.identity).inserted else {
                throw PackError(message: "Duplicate resource identity for \(path)")
            }
            let original = try Data(contentsOf: url, options: .mappedIfSafe)
            let encrypted = try await store.matReader(for: path)
            guard encrypted.matByteCount == original.count else { throw PackError(message: "Length mismatch: \(path)") }
            var offset = 0
            while offset < original.count {
                let block = try await encrypted.readMatBytes(from: offset, through: original.count)
                let end = offset + block.count
                guard block.elementsEqual(original[offset..<end]) else {
                    throw PackError(message: "Byte mismatch: \(path) at offset \(offset)")
                }
                offset = end
            }
        }
        for archive in format.matArchiveURLs.indices {
            let directory = try await store.matDirectory(for: archive)
            guard Set(directory.keys) == identities[archive, default: []] else {
                throw PackError(message: "Archive contains entries outside the source set.")
            }
        }
    }
}
