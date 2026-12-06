import CryptoKit
import Darwin
import Foundation

private struct Release: Encodable {
    let version: String
    let artifact: URL
    let sha256: String
}

private struct SignedEnvelope: Encodable {
    let payload: Data
    let signature: Data
}

private enum UpdateError: Error {
    case usage, keyPermissions, invalidKey, invalidArtifact
}

private func signingKey(file: String) throws -> Curve25519.Signing.PrivateKey {
    let descriptor = open(file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
    guard descriptor >= 0 else { throw UpdateError.keyPermissions }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    var status = stat()
    guard fstat(descriptor, &status) == 0,
          (status.st_mode & S_IFMT) == S_IFREG,
          status.st_mode & 0o077 == 0,
          status.st_uid == geteuid(),
          let bytes = try handle.read(upToCount: 128) else { throw UpdateError.keyPermissions }
    let raw: Data? = if bytes.count == 32 {
        bytes
    } else {
        Data(base64Encoded: String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    guard let raw, raw.count == 32 else { throw UpdateError.invalidKey }
    return try Curve25519.Signing.PrivateKey(rawRepresentation: raw)
}

private func checksum(file: String) throws -> String {
    let source = try FileHandle(forReadingFrom: URL(fileURLWithPath: file))
    var hash = SHA256()
    var total = 0
    while let bytes = try source.read(upToCount: 1_048_576), !bytes.isEmpty {
        hash.update(data: bytes)
        total += bytes.count
    }
    guard total > 0 else { throw UpdateError.invalidArtifact }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

private func sign(arguments: [String]) throws {
    if arguments.count == 3, arguments[1] == "--public-key" {
        let key = try signingKey(file: arguments[2])
        print(key.publicKey.rawRepresentation.base64EncodedString())
        return
    }
    guard arguments.count == 6 else { throw UpdateError.usage }
    let key = try signingKey(file: arguments[1])
    let localArtifact = arguments[2]
    let version = arguments[3]
    let destination = URL(fileURLWithPath: arguments[5])
    guard let artifact = URL(string: arguments[4]), artifact.scheme == "https", artifact.host != nil,
          artifact.user == nil, artifact.password == nil, artifact.fragment == nil,
          artifact.pathExtension == "dmg", localArtifact.hasSuffix(".dmg"),
          version.wholeMatch(of: #/[0-9]+\.[0-9]+\.[0-9]+(?:-[a-zA-Z0-9.-]+)?/#) != nil else { throw UpdateError.invalidArtifact }
    let release = Release(version: version, artifact: artifact, sha256: try checksum(file: localArtifact))
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let payload = try encoder.encode(release)
    let manifest = SignedEnvelope(payload: payload, signature: try key.signature(for: payload))
    try encoder.encode(manifest).write(to: destination, options: [.atomic])
}

do {
    try sign(arguments: CommandLine.arguments)
} catch {
    let message: String
    switch error {
    case UpdateError.keyPermissions: message = "Use an owner-only, regular signing key file."
    case UpdateError.invalidKey: message = "Expected a 32-byte raw or base64 Ed25519 seed."
    case UpdateError.invalidArtifact: message = "Use a DMG, a semantic version and an HTTPS artifact URL."
    case UpdateError.usage: message = """
        Usage: scripts/sign-update KEY_FILE DMG VERSION HTTPS_URL MANIFEST_FILE
               scripts/sign-update --public-key KEY_FILE
        """
    default: message = "The release manifest could not be signed."
    }
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}
