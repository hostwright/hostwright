import Foundation
import HostwrightCore
import HostwrightHealth
import HostwrightRuntime
import HostwrightState

extension HostwrightCLI {
    static func doctorStateSnapshot(
        resolution: HostwrightLocalPathResolution?,
        pathStatus: (
            readiness: HostwrightLocalPathReadiness,
            targetExists: Bool,
            legacyExists: Bool,
            migrationJournalExists: Bool,
            policyError: String?
        )?
    ) -> (snapshot: DoctorStateSnapshot, isWorker: Bool) {
        guard let resolution, let pathStatus else {
            return (DoctorStateSnapshot(
                availability: .inspectionFailed,
                diagnostic: "The state path could not be resolved for immutable inspection."
            ), false)
        }
        guard pathStatus.targetExists else {
            return (DoctorStateSnapshot(availability: .absent), false)
        }
        guard pathStatus.readiness != .blockedConflict,
              pathStatus.readiness != .blockedPolicy else {
            return (DoctorStateSnapshot(
                availability: .inspectionFailed,
                diagnostic: pathStatus.policyError
                    ?? "State integrity inspection was refused because path policy is blocked."
            ), false)
        }

        let configuration = StateStoreConfiguration(localPathResolution: resolution)
        let report: StateIntegrityReport
        let isWorker: Bool
        do {
            (report, isWorker) = try StateIntegrityService(
                store: SQLiteStateStore(configuration: configuration)
            ).inspectNonMutatingWithWorkerMembership()
        } catch {
            return (DoctorStateSnapshot(
                availability: .inspectionFailed,
                diagnostic: doctorDiagnostic(error),
                recommendedAction: doctorStateInspectionRemediation(error)
            ), false)
        }
        let diagnostic = report.checks
            .filter { $0.status != .passed }
            .prefix(3)
            .map(\.message)
            .joined(separator: "; ")
        let availability: DoctorStateAvailability
        switch report.health {
        case .healthy:
            availability = .healthy
        case .degraded:
            availability = .degraded
        case .unrecoverable:
            availability = .unrecoverable
        }
        return (DoctorStateSnapshot(
            availability: availability,
            stateSchemaVersion: report.stateSchemaVersion,
            databaseSHA256: report.databaseSHA256,
            diagnostic: diagnostic.isEmpty ? nil : doctorBounded(diagnostic),
            recommendedAction: doctorBounded(report.recommendedAction)
        ), isWorker)
    }

    private static func doctorStateInspectionRemediation(_ error: Error) -> String {
        guard let error = error as? StateStoreError else {
            return "Run hostwright state integrity after the state file becomes stable; use explicit recovery only if that check proves damage."
        }
        switch error {
        case .databaseLocked:
            return "Wait for the active state operation to finish, then run hostwright doctor again."
        case .maintenanceRecoveryRequired:
            return "Run hostwright state recover, verify integrity, then run hostwright doctor again."
        case .pathPolicyViolation, .invalidPath:
            return "Correct state ownership, permissions, ACL, symlink, or file-identity policy before retrying doctor."
        case .corruptDatabase, .incompatibleSchema:
            return "Run hostwright state integrity and use a verified backup or explicit recovery only if the report confirms damage."
        default:
            return "Run hostwright state integrity after the state file becomes stable; use explicit recovery only if that check proves damage."
        }
    }

    static func doctorDiagnostic(_ error: Error) -> String {
        doctorBounded(String(describing: error))
    }

    static func doctorBounded(_ value: String) -> String {
        let normalized = RuntimeRedactionPolicy.default.redact(value)
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        return String(normalized.prefix(512))
    }
}
