import Foundation
import Testing
@testable import monkeys

private struct Checkout {
    let directory: URL

    init(git: Bool = true) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if git { try runGit(["init", "--quiet"]) }
    }

    func runGit(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git", "-C", directory.path] + arguments
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    func put(_ contents: Data, at relative: String) throws {
        let url = directory.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url)
    }

    func project(_ contents: String) throws -> Project {
        try put(Data(contents.utf8), at: projectFileName)
        return try parseProject(at: directory.appendingPathComponent(projectFileName).path, directory: directory.path)
    }

    func contents(at relative: String) -> Data? {
        FileManager.default.contents(atPath: directory.appendingPathComponent(relative).path)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

private let certificate = Data((0..<4096).map { UInt8($0 % 256) })

@Test func readsFileLinesUnderTheirProfiles() throws {
    let checkout = try Checkout(git: false)
    defer { checkout.remove() }
    let project = try checkout.project("+example\n@test,production\n./certs/shared.bin\n@production\nPORT=80\n./certs/production.bin\n")
    #expect(project.files(for: "example.test") == ["./certs/shared.bin"])
    #expect(project.files(for: "example.production") == ["./certs/shared.bin", "./certs/production.bin"])
    #expect(project.keys(for: "example.production").isEmpty)
}

@Test(arguments: ["./", "./../outside", "./certs//a.bin", "./certs/./a.bin", "./config/.env.local", "./.env"])
func refusesFileLinesThatAreNotPlainPaths(line: String) throws {
    #expect(filePathProblem(line) != nil)
}

@Test(arguments: ["./certs/a.bin", "./.envrc", "./Local.xcconfig", "./with space/a b.bin"])
func acceptsPlainPaths(line: String) throws {
    #expect(filePathProblem(line) == nil)
}

@Test func refusesAFileListedTwiceForOneProfile() throws {
    let checkout = try Checkout(git: false)
    defer { checkout.remove() }
    #expect(throws: StoreFailure.self) { try checkout.project("@test\n./a.bin\n./a.bin\n") }
}

@Test func bundleCarriesFilesByteForByte() throws {
    let file = PackedFile(path: "./with space/cert.bin", contents: certificate)
    let empty = PackedFile(path: "./empty", contents: Data())
    let bundle = ProfileBundle(
        namespace: "example", blocks: [BundleBlock(profiles: ["example.test"], entries: [])],
        values: [ValueBlock(profiles: ["example.test"], entries: [ValueEntry(key: "PORT", value: "3000")])],
        files: [FileBlock(profiles: ["example.test"], files: [file, empty])])
    let read = try deserialized(serialized(bundle))
    #expect(read.files.count == 1)
    #expect(read.files[0].profiles == ["example.test"])
    #expect(read.files[0].files.map(\.path) == ["./with space/cert.bin", "./empty"])
    #expect(read.files[0].files.map(\.contents) == [certificate, Data()])
    #expect(read.values[0].entries.map(\.value) == ["3000"])
}

@Test func packsOnlyFilesGitIgnores() throws {
    let checkout = try Checkout()
    defer { checkout.remove() }
    try checkout.put(Data("certs/\n".utf8), at: ".gitignore")
    try checkout.put(certificate, at: "certs/dev.bin")
    try checkout.put(Data("tracked".utf8), at: "tracked.txt")
    try checkout.runGit(["add", "tracked.txt"])

    let ignored = try checkout.project("+example\n@test\n./certs/dev.bin\n@production\n./certs/production.bin\n")
    let packed = try packedFiles(ignored, for: ["example.test"])
    #expect(packed.map(\.profiles) == [["example.test"]])
    #expect(packed[0].files.map(\.contents) == [certificate])

    #expect(throws: StoreFailure.self) { try packedFiles(ignored, for: ["example.production"]) }
    let tracked = try checkout.project("@test\n./tracked.txt\n")
    #expect(throws: StoreFailure.self) { try packedFiles(tracked, for: ["test"]) }
}

@Test func unpackWritesFilesPrivatelyAndLeavesSameOnesAlone() throws {
    let checkout = try Checkout()
    defer { checkout.remove() }
    let blocks = [FileBlock(profiles: ["test"], files: [PackedFile(path: "./certs/dev.bin", contents: certificate)])]
    let first = try plannedFileWrites(blocks, in: checkout.directory.path)
    #expect(first.map(\.isUnchanged) == [false])
    try writeUnpackedFiles(first)
    #expect(checkout.contents(at: "certs/dev.bin") == certificate)
    let mode = try FileManager.default.attributesOfItem(atPath: first[0].destination)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    #expect(try plannedFileWrites(blocks, in: checkout.directory.path).map(\.isUnchanged) == [true])
}

@Test func unpackRefusesToReplaceADifferentFileWithoutAnAnswer() throws {
    let checkout = try Checkout()
    defer { checkout.remove() }
    try checkout.put(Data("mine".utf8), at: "certs/dev.bin")
    let blocks = [FileBlock(profiles: ["test"], files: [PackedFile(path: "./certs/dev.bin", contents: certificate)])]
    #expect(throws: StoreFailure.self) { try plannedFileWrites(blocks, in: checkout.directory.path) }
    #expect(checkout.contents(at: "certs/dev.bin") == Data("mine".utf8))
}

@Test(arguments: ["./../escaped.bin", "./linked/escaped.bin"])
func unpackRefusesPathsLeavingTheCheckout(path: String) throws {
    let checkout = try Checkout()
    let outside = try Checkout(git: false)
    defer { checkout.remove(); outside.remove() }
    try FileManager.default.createSymbolicLink(at: checkout.directory.appendingPathComponent("linked"), withDestinationURL: outside.directory)
    let blocks = [FileBlock(profiles: ["test"], files: [PackedFile(path: path, contents: certificate)])]
    #expect(throws: StoreFailure.self) { try plannedFileWrites(blocks, in: checkout.directory.path) }
    #expect(outside.contents(at: "escaped.bin") == nil)
}

@Test func unpackListsTheFilesTheProjectLacks() throws {
    let checkout = try Checkout()
    defer { checkout.remove() }
    _ = try checkout.project("+example\n@test,production\nDATABASE_URL\n")
    let blocks = [
        FileBlock(profiles: ["example.test", "example.production"], files: [PackedFile(path: "./certs/shared.bin", contents: certificate)]),
    ]
    try reconcileFileLines(blocks, in: checkout.directory.path)
    try reconcileFileLines(blocks, in: checkout.directory.path)
    let project = try parseProject(at: checkout.directory.appendingPathComponent(projectFileName).path, directory: checkout.directory.path)
    #expect(project.files(for: "example.test") == ["./certs/shared.bin"])
    #expect(project.files(for: "example.production") == ["./certs/shared.bin"])
}

@Test func doctorCountsAMissingFileAsMissing() throws {
    let checkout = try Checkout()
    defer { checkout.remove() }
    try checkout.put(certificate, at: "certs/dev.bin")
    let project = try checkout.project("@test\n./certs/dev.bin\n@production\n./certs/production.bin\n")
    let report = doctorReport(in: project, stored: [], isShort: true)
    #expect(report.isIncomplete)
    #expect(report.lines == ["missing @production: ./certs/production.bin"])
}
