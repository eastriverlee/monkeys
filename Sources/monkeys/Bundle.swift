import Crypto
import Foundation
import _CryptoExtras

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

let bundleSuffix = ".monsecrets"
private let bundleFormat = "monkeys bundle 1"
private let saltLength = 16

struct ScryptCost {
    let log2Rounds: Int
    let blockSize: Int
    let parallelism: Int

    static let current = ScryptCost(log2Rounds: 17, blockSize: 8, parallelism: 1)

    var headerFields: String { "scrypt \(log2Rounds) \(blockSize) \(parallelism)" }

    var isAffordable: Bool {
        (10...22).contains(log2Rounds) && (1...32).contains(blockSize) && (1...8).contains(parallelism)
    }
}

private func bundleHeader(_ cost: ScryptCost) -> String {
    bundleFormat + " " + cost.headerFields
}

private func costInHeader(_ line: Substring) -> ScryptCost? {
    let words = line.split(separator: " ")
    guard words.count >= 3, words[0...2].joined(separator: " ") == bundleFormat else { return nil }
    let fields = Array(words.dropFirst(3))
    if fields.isEmpty { return .current }
    guard fields.count == 4, fields[0] == "scrypt",
          let log2Rounds = Int(fields[1]), let blockSize = Int(fields[2]), let parallelism = Int(fields[3]) else { return nil }
    let cost = ScryptCost(log2Rounds: log2Rounds, blockSize: blockSize, parallelism: parallelism)
    return cost.isAffordable ? cost : nil
}

struct BundleBlock {
    let profiles: [String]
    let entries: [(name: String, values: [String])]
}

struct ProfileBundle {
    let namespace: String?
    let blocks: [BundleBlock]
    let values: [ValueBlock]
    let files: [FileBlock]
}

private let valuesMarker = "values"
private let filesMarker = "files"

func bundlePath(_ argument: String) -> String {
    argument.hasSuffix(bundleSuffix) ? argument : argument + bundleSuffix
}

private func readPassphrase(confirming: Bool) throws -> String {
    guard isTerminal(STDIN_FILENO) else {
        let piped = FileHandle.standardInput.readDataToEndOfFile()
        let first = String(decoding: piped, as: UTF8.self).split(separator: "\n", maxSplits: 1).first ?? ""
        guard !first.isEmpty else { throw StoreFailure.bundleFailed("no passphrase on standard input") }
        return String(first)
    }
    guard let entered = getpass("passphrase: ").map({ String(cString: $0) }), !entered.isEmpty else {
        throw StoreFailure.bundleFailed("no passphrase was given")
    }
    guard confirming else { return entered }
    guard let again = getpass("again: ").map({ String(cString: $0) }), again == entered else {
        throw StoreFailure.bundleFailed("the passphrases differ")
    }
    return entered
}

private let passphraseAlphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
private let passphraseLength = 24

/// Drawn uniformly, rejecting the bytes that would favour the front of the alphabet.
func generatedPassphrase() -> String {
    let alphabet = passphraseAlphabet
    let limit = UInt8(256 - (256 % alphabet.count))
    var drawn = ""
    while drawn.count < passphraseLength {
        let byte = UInt8.random(in: .min ... .max)
        guard byte < limit else { continue }
        drawn.append(alphabet[Int(byte) % alphabet.count])
    }
    return drawn
}

private func derivedKey(_ passphrase: String, salt: Data, cost: ScryptCost) throws -> SymmetricKey {
    try KDF.Scrypt.deriveKey(
        from: Data(passphrase.utf8), salt: salt, outputByteCount: 32,
        rounds: 1 << cost.log2Rounds, blockSize: cost.blockSize, parallelism: cost.parallelism
    )
}

private func randomSalt() -> Data {
    Data((0..<saltLength).map { _ in UInt8.random(in: .min ... .max) })
}

private func encodedEntry(_ entry: (name: String, values: [String])) -> String {
    let encoded = entry.values.map { Data($0.utf8).base64EncodedString() }
    return entry.name + "=" + encoded.joined(separator: ",")
}

private func serializedBlock(_ block: BundleBlock, in namespace: String?) -> [String] {
    let written = block.profiles.map { shortened($0, in: namespace) }
    return ["@" + written.joined(separator: ",")] + block.entries.map(encodedEntry)
}

private func serializedValues(_ block: ValueBlock, in namespace: String?) -> [String] {
    let written = block.profiles.map { shortened($0, in: namespace) }
    return ["@" + written.joined(separator: ",")] + block.entries.map { $0.key + "=" + Data($0.value.utf8).base64EncodedString() }
}

private func serializedFiles(_ block: FileBlock, in namespace: String?) -> [String] {
    let written = block.profiles.map { shortened($0, in: namespace) }
    return ["@" + written.joined(separator: ",")] + block.files.map { $0.contents.base64EncodedString() + " " + $0.path }
}

func serialized(_ bundle: ProfileBundle) -> Data {
    let header = bundle.namespace.map { ["+" + $0] } ?? []
    let secrets = bundle.blocks.flatMap { serializedBlock($0, in: bundle.namespace) }
    let values = bundle.values.isEmpty ? [] : [valuesMarker] + bundle.values.flatMap { serializedValues($0, in: bundle.namespace) }
    let files = bundle.files.isEmpty ? [] : [filesMarker] + bundle.files.flatMap { serializedFiles($0, in: bundle.namespace) }
    return Data((header + secrets + values + files).joined(separator: "\n").utf8)
}

private func bundleProfiles(_ line: Substring, namespace: String?) throws -> [String] {
    let profiles = line.dropFirst().split(separator: ",").map(String.init)
    guard !profiles.isEmpty, profiles.allSatisfy(isValidProfileName) else {
        throw StoreFailure.bundleFailed("the bundle carries no profile")
    }
    return profiles.map { prefixed($0, with: namespace) }
}

private func deserializedFiles(_ lines: [Substring], namespace: String?) throws -> [FileBlock] {
    var blocks: [FileBlock] = []
    for line in lines {
        if line.hasPrefix("@") {
            blocks.append(FileBlock(profiles: try bundleProfiles(line, namespace: namespace), files: []))
            continue
        }
        let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
        guard let current = blocks.popLast(), parts.count == 2,
              let contents = Data(base64Encoded: String(parts[0])) else {
            throw StoreFailure.bundleFailed("a line in the bundle is not a file")
        }
        let file = PackedFile(path: String(parts[1]), contents: contents)
        blocks.append(FileBlock(profiles: current.profiles, files: current.files + [file]))
    }
    return blocks
}

private func deserializedValues(_ lines: [Substring], namespace: String?) throws -> [ValueBlock] {
    var blocks: [ValueBlock] = []
    for line in lines {
        if line.hasPrefix("@") {
            blocks.append(ValueBlock(profiles: try bundleProfiles(line, namespace: namespace), entries: []))
            continue
        }
        let parts = line.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        guard let current = blocks.popLast(), parts.count == 2, isValidKey(String(parts[0])),
              let decoded = Data(base64Encoded: String(parts[1])) else {
            throw StoreFailure.bundleFailed("a line in the bundle is not KEY=value")
        }
        let entry = ValueEntry(key: String(parts[0]), value: String(decoding: decoded, as: UTF8.self))
        blocks.append(ValueBlock(profiles: current.profiles, entries: current.entries + [entry]))
    }
    return blocks
}

func deserialized(_ plaintext: Data) throws -> ProfileBundle {
    var namespace: String?
    var blocks: [BundleBlock] = []
    var lines = String(decoding: plaintext, as: UTF8.self).split(separator: "\n")[...]
    var fileLines: [Substring] = []
    if let marker = lines.firstIndex(where: { $0 == filesMarker }) {
        fileLines = Array(lines[(marker + 1)...])
        lines = lines[..<marker]
    }
    var valueLines: [Substring] = []
    if let marker = lines.firstIndex(where: { $0 == valuesMarker }) {
        valueLines = Array(lines[(marker + 1)...])
        lines = lines[..<marker]
    }
    for line in lines {
        if line.hasPrefix("+") {
            let name = String(line.dropFirst())
            guard namespace == nil, blocks.isEmpty, isValidProfileName(name) else {
                throw StoreFailure.bundleFailed("the bundle's +namespace line is not first, or not a name")
            }
            namespace = name
            continue
        }
        if line.hasPrefix("@") {
            let profiles = line.dropFirst().split(separator: ",").map(String.init)
            guard !profiles.isEmpty, profiles.allSatisfy(isValidProfileName) else {
                throw StoreFailure.bundleFailed("the bundle carries no profile")
            }
            blocks.append(BundleBlock(profiles: profiles.map { prefixed($0, with: namespace) }, entries: []))
            continue
        }
        let parts = line.split(separator: "=", maxSplits: 1)
        guard let current = blocks.popLast(), parts.count == 2, isValidKey(String(parts[0])) else {
            throw StoreFailure.bundleFailed("a line in the bundle is not KEY=secret")
        }
        let encoded = parts[1].split(separator: ",", omittingEmptySubsequences: false)
        let decoded = encoded.compactMap { Data(base64Encoded: String($0)) }
        guard decoded.count == encoded.count, decoded.count == current.profiles.count else {
            throw StoreFailure.bundleFailed("a line in the bundle is not KEY=secret")
        }
        let entry = (String(parts[0]), decoded.map { String(decoding: $0, as: UTF8.self) })
        blocks.append(BundleBlock(profiles: current.profiles, entries: current.entries + [entry]))
    }
    guard !blocks.isEmpty else { throw StoreFailure.bundleFailed("the bundle carries no profile") }
    return ProfileBundle(
        namespace: namespace, blocks: blocks,
        values: try deserializedValues(valueLines, namespace: namespace),
        files: try deserializedFiles(fileLines, namespace: namespace))
}

/// Generated and put on the clipboard where there is one, since the passphrase is the
/// only part of a bundle a person chooses, and the part they choose worst.
enum PassphraseOrigin {
    case chosen
    case clipboard
}

private func passphraseForWriting(asking: Bool) throws -> (String, PassphraseOrigin) {
    guard !asking, isTerminal(STDIN_FILENO) else { return (try readPassphrase(confirming: true), .chosen) }
    guard hasClipboard() else {
        printToStandardError(messageStyle("no clipboard here, so this one is yours to choose", .dim))
        return (try readPassphrase(confirming: true), .chosen)
    }
    let drawn = generatedPassphrase()
    try writeToClipboard(drawn)
    return (drawn, .clipboard)
}

@discardableResult
func writeBundle(_ bundle: ProfileBundle, to path: String, asking: Bool = false) throws -> PassphraseOrigin {
    let (passphrase, origin) = try passphraseForWriting(asking: asking)
    let salt = randomSalt()
    let cost = ScryptCost.current
    let sealed = try ChaChaPoly.seal(serialized(bundle), using: try derivedKey(passphrase, salt: salt, cost: cost))
    let body = (salt + sealed.combined).base64EncodedString()
    let contents = bundleHeader(cost) + "\n" + body + "\n"
    guard FileManager.default.createFile(atPath: path, contents: Data(contents.utf8), attributes: [.posixPermissions: 0o600]) else {
        throw StoreFailure.bundleFailed("cannot write \(path)")
    }
    return origin
}

func readBundle(from path: String) throws -> ProfileBundle {
    guard let contents = FileManager.default.contents(atPath: path) else {
        throw StoreFailure.bundleFailed("cannot read \(path)")
    }
    let lines = String(decoding: contents, as: UTF8.self).split(separator: "\n")
    guard lines.count == 2, let cost = costInHeader(lines[0]), let raw = Data(base64Encoded: String(lines[1])),
          raw.count > saltLength else {
        throw StoreFailure.bundleFailed("\(path) is not a monkeys bundle")
    }
    let passphrase = try readPassphrase(confirming: false)
    let key = try derivedKey(passphrase, salt: raw.prefix(saltLength), cost: cost)
    do {
        let sealed = try ChaChaPoly.SealedBox(combined: raw.dropFirst(saltLength))
        return try deserialized(try ChaChaPoly.open(sealed, using: key))
    } catch is CryptoKitError {
        throw StoreFailure.bundleFailed("wrong passphrase, or \(path) is damaged")
    }
}

func blockText(_ blocks: [Block], in namespace: String?) -> String {
    blocks.map { block in
        let written = block.profiles.map { shortened($0, in: namespace) }
        return (["@" + written.joined(separator: ",")] + block.keys).joined(separator: "\n")
    }.joined(separator: "\n") + "\n"
}

func projectFileContents(namespace: String?, _ blocks: [Block]) -> String {
    let header = namespace.map { "+" + $0 + "\n" } ?? ""
    return header + blockText(blocks, in: namespace)
}
