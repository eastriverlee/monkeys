struct DoctorReport {
    let lines: [String]
    let isIncomplete: Bool
}

private func storedMark(_ isStored: Bool) -> String {
    isStored ? outputStyle("✓", .good) : outputStyle("✗", .bad)
}

private func doctorProfileLines(_ profile: String, project: Project, stored: Set<String>, untracked: [UntrackedKey]) -> [String] {
    let label = profile == project.defaultProfile ? outputStyle("  default", .dim) : ""
    let header = outputStyle("@" + project.shortName(profile), .bold) + label
    let keys = project.keys(for: profile).map { key in
        "  " + storedMark(stored.contains(profile + "/" + key)) + " " + key
    }
    let values = project.values(for: profile).map { entry in
        "  " + storedMark(true) + " " + entry.key + outputStyle("=" + entry.value, .dim)
    }
    let files = project.files(for: profile).map { path in
        "  " + storedMark(hasFile(path, in: project.directory)) + " " + path
    }
    let extraKeys = untracked.filter { $0.profile == profile }.map { entry in
        "  " + outputStyle("-", .dim) + " " + entry.key
    }
    return [header] + keys + values + files + extraKeys
}

func doctorReport(in project: Project, stored: [String], isShort: Bool) -> DoctorReport {
    let names = Set(stored)
    let untracked = untrackedKeys(in: project, stored: stored)
    let extraProfiles = Set(untracked.map(\.profile)).subtracting(project.profiles).sorted()
    var lines: [String] = []
    var isIncomplete = false
    for profile in project.profiles + extraProfiles {
        let missingKeys = project.keys(for: profile).filter { !names.contains(profile + "/" + $0) }
        let missingFiles = project.files(for: profile).filter { !hasFile($0, in: project.directory) }
        let missing = missingKeys + missingFiles
        isIncomplete = isIncomplete || !missing.isEmpty
        if isShort {
            if !missing.isEmpty { lines.append("missing @\(project.shortName(profile)): " + missing.joined(separator: ",")) }
            continue
        }
        lines += doctorProfileLines(profile, project: project, stored: names, untracked: untracked)
    }
    return DoctorReport(lines: lines, isIncomplete: isIncomplete)
}
