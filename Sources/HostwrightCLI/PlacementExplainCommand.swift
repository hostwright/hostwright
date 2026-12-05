import Foundation
import HostwrightControlPlane
import HostwrightCore
import HostwrightManifest
import HostwrightReconciler
import HostwrightScheduler

public struct PlacementExplainOptions: Equatable, Sendable {
    let serviceName: String
    public let manifestPath: String
    let firstReplica: Int
    let inputDigest: String?
    let output: CLIOutputFormat

    static func parse(_ arguments: [String]) throws -> Self {
        guard arguments.count >= 3, arguments[1] == "placement", !arguments[2].hasPrefix("-"), !arguments[2].isEmpty else {
            throw CLIUsageError("Use hostwright explain placement <service>.")
        }
        var manifestPath: String?
        var firstReplica: Int?
        var inputDigest: String?
        var output: CLIOutputFormat?
        var index = 3
        while index < arguments.count {
            switch arguments[index] {
            case "--config":
                guard manifestPath == nil, arguments.indices.contains(index + 1),
                      !arguments[index + 1].isEmpty, !arguments[index + 1].hasPrefix("-") else {
                    throw CLIUsageError("explain placement accepts one --config <manifest>.")
                }
                manifestPath = arguments[index + 1]
                index += 2
            case "--from-replica":
                guard firstReplica == nil, arguments.indices.contains(index + 1),
                      let replica = Int(arguments[index + 1]), replica >= 0 else {
                    throw CLIUsageError("explain placement accepts one nonnegative --from-replica index.")
                }
                firstReplica = replica
                index += 2
            case "--input-digest":
                guard inputDigest == nil, arguments.indices.contains(index + 1),
                      arguments[index + 1].wholeMatch(of: /[0-9a-f]{64}/) != nil else {
                    throw CLIUsageError("explain placement accepts one 64-character lowercase SHA-256 input digest.")
                }
                inputDigest = arguments[index + 1]
                index += 2
            case "--json":
                guard output == nil else { throw CLIUsageError("Select one output format.") }
                output = .json
                index += 1
            case "--output":
                guard output == nil else { throw CLIUsageError("Select one output format.") }
                output = try CLICommand.parseOutputValue(arguments: arguments, index: index, commandName: "explain placement")
                index += 2
            default:
                throw CLIUsageError("explain placement accepts --config, --from-replica, --input-digest, and --output text|json.")
            }
        }
        return Self(serviceName: arguments[2], manifestPath: manifestPath ?? HostwrightIdentity.manifestFileName,
                    firstReplica: firstReplica ?? 0, inputDigest: inputDigest, output: output ?? .text)
    }
}

package struct PlacementExplanation: Sendable {
    package let decision: SchedulerDecision
    let admissions: [ManifestSchedulerAdmission]
    package let exclusions: [UUID: String]

    package init(decision: SchedulerDecision, admissions: [ManifestSchedulerAdmission], exclusions: [UUID: String]) {
        self.decision = decision
        self.admissions = admissions
        self.exclusions = exclusions
    }
}

enum PlacementExplainCommand {
    static func run(_ options: PlacementExplainOptions, environment: CLIEnvironment) throws -> CLIRunResult {
        guard let explain = environment.explainClusterPlacement,
              let scheduler = environment.lifecycleScheduler else {
            throw HostwrightDiagnostic(code: .daemonDenied, message: "Placement explanations require the authenticated control daemon.")
        }
        let text = try hostwrightReadBoundedManifestText(
            path: options.manifestPath, maximumBytes: ManifestParser.maximumUTF8Bytes, environment: environment
        )
        let manifest = try hostwrightValidatedManifest(text: text, teamProfilePath: nil, environment: environment).manifest
        guard let service = manifest.services.first(where: { $0.name == options.serviceName }),
              options.firstReplica < service.replicas else {
            throw CLIUsageError("Choose a service and replica index present in the manifest.")
        }
        let explanation = try explain(manifest, scheduler.subjectID)
        if let expected = options.inputDigest, expected != explanation.decision.inputDigest {
            throw HostwrightDiagnostic(
                code: .confirmationMismatch, message: "Placement inputs changed. Restart the explanation at replica zero."
            )
        }
        let decisions = Dictionary(uniqueKeysWithValues: explanation.decision.workloadDecisions.map { ($0.workloadID, $0) })
        let requested = explanation.admissions.filter {
            $0.serviceName == options.serviceName && $0.replicaIndex >= options.firstReplica
        }.sorted { $0.replicaIndex < $1.replicaIndex }
        var rows = try requested.prefix(8).map { admission in
            guard let decision = decisions[admission.workloadID] else {
                throw HostwrightDiagnostic(code: .controlAPIInvalid, message: "A replica is missing its scheduler explanation.")
            }
            return Replica(index: admission.replicaIndex, decision: decision)
        }
        let exclusions = Dictionary(uniqueKeysWithValues: explanation.exclusions.map {
            ($0.key.uuidString.lowercased(), $0.value)
        })
        while let last = rows.last {
            let page = Page(service: service.name, decisionID: explanation.decision.decisionID,
                            inputDigest: explanation.decision.inputDigest, replicas: rows,
                            excludedNodes: exclusions, nextReplica: last.index + 1 < service.replicas ? last.index + 1 : nil)
            let output = options.output == .json
                ? String(decoding: try ControlPlaneCanonicalJSON.encode(page), as: UTF8.self) + "\n"
                : page.text
            if output.utf8.count <= 384 * 1_024 { return CLIRunResult(standardOutput: output) }
            rows.removeLast()
        }
        throw HostwrightDiagnostic(code: .controlAPIInvalid, message: "The placement explanation exceeds the response limit.")
    }

    private struct Replica: Encodable {
        let index: Int
        let decision: SchedulerWorkloadDecision
    }

    private struct Page: Encodable {
        let kind = "placement.explain"
        let service: String
        let decisionID: UUID
        let inputDigest: String
        let replicas: [Replica]
        let excludedNodes: [String: String]
        let nextReplica: Int?

        var text: String {
            var lines = ["Advisory placement for \(service)", "Input \(inputDigest)"]
            for replica in replicas {
                let decision = replica.decision
                lines.append("Replica \(replica.index)  \(decision.outcome.rawValue)")
                lines.append("  \(decision.explanation.summary)")
                if let node = decision.chosenNodeID, let score = decision.scoreComponents {
                    lines.append("  Chosen \(node.uuidString.lowercased())  score \(score.totalBasisPoints)")
                }
                for alternative in decision.feasibleAlternatives {
                    lines.append("  Alternative \(alternative.nodeID.uuidString.lowercased())  score \(alternative.scoreComponents.totalBasisPoints)")
                }
                for failure in decision.filterFailures {
                    lines.append("  Filtered \(failure.nodeID.uuidString.lowercased())  \(failure.code.rawValue): \(failure.message)")
                }
            }
            for (node, reason) in excludedNodes.sorted(by: { $0.key < $1.key }) {
                lines.append("  Excluded \(node)  \(reason)")
            }
            if let nextReplica { lines.append("Continue with --from-replica \(nextReplica) --input-digest \(inputDigest)") }
            return lines.joined(separator: "\n") + "\n"
        }
    }
}
