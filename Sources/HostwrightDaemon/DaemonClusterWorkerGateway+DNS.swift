import Foundation
import HostwrightCLI
import HostwrightState

extension DaemonClusterWorkerGateway {
    private struct DNSRefresh: Equatable {
        let binding: ClusterAssignmentBinding
        let readiness: Set<UUID>
    }

    func runDNSRefresh(environment: CLIEnvironment) async {
        let journal = ClusterWorkerAssignmentJournal(store: store)
        let membership = ClusterWorkerMembershipRepository(store: store)
        let dns = ClusterWorkerProjectDNS(store: store, environment: environment)
        var cursor: UUID?
        var applied: [UUID: DNSRefresh] = [:]
        while !Task.isCancelled {
            do {
                let credential = try membership.workerCredential()
                let projects = try journal.currentProjects(after: cursor)
                for project in projects {
                    try Task.checkCancellation()
                    guard let assignment = try journal.current(project: project) else {
                        applied[project] = nil
                        continue
                    }
                    let intent = DNSRefresh(binding: assignment.binding, readiness: readyPlacements(for: assignment.binding))
                    guard applied[project] != intent else { continue }
                    do {
                        let refreshed = try await dns.refresh(assignment, readyPlacements: intent.readiness) {
                            try Task.checkCancellation()
                            guard try membership.workerCredential() == credential,
                                  try journal.current(project: project) == assignment,
                                  self.readyPlacements(for: assignment.binding) == intent.readiness else {
                                throw ClusterAssignmentStateError.staleAssignment
                            }
                        }
                        if refreshed { applied[project] = intent }
                    } catch is CancellationError {
                        return
                    } catch {
                        applied[project] = nil
                    }
                }
                cursor = projects.count == ClusterWorkerAssignmentJournal.maximumProjectPageSize ? projects.last : nil
                try await Task.sleep(for: cursor == nil ? .seconds(2) : .milliseconds(25))
            } catch is CancellationError {
                return
            } catch {
                cursor = nil
                applied.removeAll(keepingCapacity: true)
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
            }
        }
    }
}
