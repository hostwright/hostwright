import Foundation

public enum DistributionPackageVersion {
    public static func make(from semanticVersion: String) throws -> String {
        _ = try DistributionSemanticVersion(parsing: semanticVersion)
        let withoutBuild = semanticVersion.split(separator: "+", maxSplits: 1).first.map(String.init)
            ?? semanticVersion
        let components = withoutBuild.split(separator: "-", maxSplits: 1).map(String.init)
        let core = components[0]
        guard isValid(core) else {
            throw DistributionError.invalidArguments("Installer package versions require ASCII decimal components.")
        }
        // dev.N < rc.N < stable within an ordered installer release line.
        let channelOrdered = core.hasPrefix("0.0.") && compare(core, "0.0.2") != .orderedAscending
        guard components.count == 2 else { return channelOrdered ? core + ".2000" : core }
        let prerelease = components[1]
        if prerelease == "dev" { return core + ".0" }
        let identifiers = prerelease.split(separator: ".", omittingEmptySubsequences: false)
        guard identifiers.count == 2,
              let qualification = identifiers.last,
              !qualification.isEmpty,
              qualification.utf8.allSatisfy({ (48...57).contains($0) }),
              qualification == "0" || !qualification.hasPrefix("0") else {
            throw DistributionError.invalidArguments(
                "Installer package versions support stable semantic versions, dev.N, or rc.1 through rc.99 on the 0.0.x series starting with v0.0.2."
            )
        }
        if channelOrdered, identifiers[0] == "rc",
           let number = Int(qualification), (1...99).contains(number) {
            return core + ".\(1000 + number)"
        }
        guard identifiers[0] == "dev",
              !channelOrdered || (Int(qualification).map { (0..<1000).contains($0) } ?? false) else {
            throw DistributionError.invalidArguments(
                "The release channel or qualification number is outside the supported package version range."
            )
        }
        return core + "." + qualification
    }

    public static func isValid(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 3 && parts.allSatisfy { part in
            !part.isEmpty && part.utf8.allSatisfy { (48...57).contains($0) }
                && (part == "0" || !part.hasPrefix("0"))
        }
    }

    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        guard isValid(lhs), isValid(rhs) else { return .orderedSame }
        let left = lhs.split(separator: ".").map(String.init)
        let right = rhs.split(separator: ".").map(String.init)
        for index in 0..<max(left.count, right.count) {
            let l = index < left.count ? left[index] : "0"
            let r = index < right.count ? right[index] : "0"
            if l.count != r.count { return l.count < r.count ? .orderedAscending : .orderedDescending }
            if l != r { return l < r ? .orderedAscending : .orderedDescending }
        }
        return .orderedSame
    }
}
