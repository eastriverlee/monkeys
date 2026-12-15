import Foundation

let filePathPrefix = "./"

struct PackedFile {
    let path: String
    let contents: Data
}

struct FileBlock {
    let profiles: [String]
    let files: [PackedFile]
}

func filePathProblem(_ path: String) -> String? {
    guard path.hasPrefix(filePathPrefix) else { return "\(path) is not a file path: ./dir/name" }
    let parts = path.dropFirst(filePathPrefix.count).split(separator: "/", omittingEmptySubsequences: false)
    if parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) {
        return "\(path) is not a file path below \(projectFileName): ./dir/name, with no empty, . or .. part"
    }
    if let name = parts.last, isDotenvName(String(name)) {
        return "\(path) is a dotenv file; monkeys eat moves it into the vault and \(projectFileName)"
    }
    return nil
}

func absolutePath(of path: String, in directory: String) -> String {
    directory + "/" + path.dropFirst(filePathPrefix.count)
}

private func isRegularFile(_ path: String) -> Bool {
    let type = try? FileManager.default.attributesOfItem(atPath: path)[.type] as? FileAttributeType
    return type == .typeRegular
}

func hasFile(_ path: String, in directory: String) -> Bool {
    isRegularFile(absolutePath(of: path, in: directory))
}

private func gitExitStatus(_ arguments: [String], in directory: String) throws -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["git", "-C", directory] + arguments
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do {
        try process.run()
    } catch {
        throw StoreFailure.bundleFailed("git would not start, so pack cannot tell which files it ignores: \(error)")
    }
    process.waitUntilExit()
    return process.terminationStatus
}

private func isLeftOutByGit(_ path: String, in directory: String) throws -> Bool {
    let relative = String(path.dropFirst(filePathPrefix.count))
    let isIgnored: Int32 = 0
    let isNotIgnored: Int32 = 1
    switch try gitExitStatus(["check-ignore", "--quiet", "--", relative], in: directory) {
    case isIgnored: return true
    case isNotIgnored: return false
    default: return true
    }
}

private func packableContents(_ path: String, in directory: String) throws -> Data {
    let full = absolutePath(of: path, in: directory)
    guard isRegularFile(full) else {
        throw StoreFailure.bundleFailed("\(path) is not a file here, so there is nothing to pack")
    }
    guard try isLeftOutByGit(path, in: directory) else {
        throw StoreFailure.bundleFailed("\(path) is not ignored by git; pack carries only the files git leaves out")
    }
    guard let contents = FileManager.default.contents(atPath: full) else {
        throw StoreFailure.bundleFailed("cannot read \(path)")
    }
    return contents
}

func packedFiles(_ project: Project?, for profiles: [String]) throws -> [FileBlock] {
    guard let project else { return [] }
    return try project.blocks.compactMap { block in
        let kept = block.profiles.filter(profiles.contains)
        guard !kept.isEmpty, !block.files.isEmpty else { return nil }
        let files = try block.files.map { PackedFile(path: $0, contents: try packableContents($0, in: project.directory)) }
        return FileBlock(profiles: kept, files: files)
    }
}

struct FileWrite {
    let file: PackedFile
    let destination: String
    let isUnchanged: Bool
}

private func uniqueFiles(_ blocks: [FileBlock]) -> [PackedFile] {
    var seen: Set<String> = []
    return blocks.flatMap(\.files).filter { seen.insert($0.path).inserted }
}

private func isInside(_ path: String, _ root: String) -> Bool {
    path == root || path.hasPrefix(root + "/")
}

private func nearestExistingDirectory(above path: String) -> URL {
    var directory = URL(fileURLWithPath: path).deletingLastPathComponent()
    while !FileManager.default.fileExists(atPath: directory.path) { directory = directory.deletingLastPathComponent() }
    return directory
}

private func checkedDestination(_ path: String, in root: String) throws -> String {
    if let problem = filePathProblem(path) { throw StoreFailure.bundleFailed("the bundle carries \(problem)") }
    let destination = absolutePath(of: path, in: root)
    let resolvedRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
    let resolvedParent = nearestExistingDirectory(above: destination).resolvingSymlinksInPath().path
    guard isInside(resolvedParent, resolvedRoot) else {
        throw StoreFailure.bundleFailed("\(path) leads outside \(abbreviatingHome(root)) through a link; nothing was written")
    }
    let type = try? FileManager.default.attributesOfItem(atPath: destination)[.type] as? FileAttributeType
    guard type == nil || type == .typeRegular else {
        throw StoreFailure.bundleFailed("\(path) is already something other than a file; nothing was written")
    }
    return destination
}

private func confirmedReplacement(_ path: String) throws {
    let question = "\(path) here differs from the bundle's. replace it?"
    guard askYesOrNo(question) else {
        throw StoreFailure.bundleFailed("nothing written. move \(path) aside and unpack again, or keep yours")
    }
}

func plannedFileWrites(_ blocks: [FileBlock], in root: String) throws -> [FileWrite] {
    let writes = try uniqueFiles(blocks).map { file in
        let destination = try checkedDestination(file.path, in: root)
        let existing = FileManager.default.contents(atPath: destination)
        return FileWrite(file: file, destination: destination, isUnchanged: existing == file.contents)
    }
    for write in writes where !write.isUnchanged && FileManager.default.fileExists(atPath: write.destination) {
        try confirmedReplacement(write.file.path)
    }
    return writes
}

private func writeFile(_ write: FileWrite) throws {
    let directory = URL(fileURLWithPath: write.destination).deletingLastPathComponent().path
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    guard FileManager.default.createFile(atPath: write.destination, contents: write.file.contents, attributes: [.posixPermissions: 0o600]) else {
        throw StoreFailure.bundleFailed("cannot write \(write.file.path)")
    }
}

func writeUnpackedFiles(_ writes: [FileWrite]) throws {
    let changed = writes.filter { !$0.isUnchanged }
    for write in changed { try writeFile(write) }
    if !changed.isEmpty {
        printToStandardError(messageStyle("wrote", .good) + " " + changed.map { messageStyle($0.file.path, .bold) }.joined(separator: ", "))
    }
    let unchanged = writes.filter(\.isUnchanged).map(\.file.path)
    if !unchanged.isEmpty {
        printToStandardError("already had " + unchanged.joined(separator: ", ") + ", the same as the bundle's")
    }
}

func reconcileFileLines(_ blocks: [FileBlock], in directory: String) throws {
    guard !blocks.isEmpty else { return }
    let project = try parseProject(at: directory + "/" + projectFileName, directory: directory)
    var additions: [FileLine] = []
    for block in blocks {
        for file in block.files {
            let lacking = block.profiles.filter { !project.files(for: $0).contains(file.path) }
            guard !lacking.isEmpty else { continue }
            let groups = lacking.count == block.profiles.count ? [block.profiles] : lacking.map { [$0] }
            additions += groups.map { FileLine(profiles: $0, path: file.path) }
        }
    }
    guard !additions.isEmpty else { return }
    try writeFileLines(additions, in: project)
    let shown = directory == FileManager.default.currentDirectoryPath ? projectFileName : abbreviatingHome(project.path)
    printToStandardError(messageStyle("wrote", .good) + " " + messageStyle(shown, .bold) + ": \(counted(additions.count, "file"))")
}
