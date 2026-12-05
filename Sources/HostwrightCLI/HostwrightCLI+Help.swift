import Dispatch
import Foundation
import HostwrightCore
import HostwrightDaemonCore
import HostwrightHealth
import HostwrightImport
import HostwrightManifest
import HostwrightObservability
import HostwrightPolicy
import HostwrightReconciler
import HostwrightRegistry
import HostwrightRuntime
import HostwrightState
import HostwrightStorage

extension HostwrightCLI {
    public static let helpText = """
    Hostwright CLI

    Usage:
      hostwright --version
      hostwright capabilities [--json|--output text|json]
      hostwright observability status [--json|--output text|json]
      hostwright metrics snapshot [--state-db <path>] [--output text|json]
      hostwright metrics export --output-path <absolute-new-path> --confirm-snapshot <sha256> [--state-db <path>] [--output text|json]
      hostwright traces inspect [--trace-id <uuid>] [--limit <1-100>] [--state-db <path>] [--output text|json]
      hostwright traces export --trace-id <uuid> --output-path <absolute-new-path> --confirm-trace <sha256> [--state-db <path>] [--output text|json]
      hostwright runtime providers [--json]
      hostwright runtime migrate [path] --to apple-cli|containerization --dry-run [--state-db <path>] [--json|--output text|json]
      hostwright runtime migrate [path] --to apple-cli|containerization --confirm-migration <token> [--state-db <path>] [--json|--output text|json]
      hostwright paths [--state-db <path>] [--json|--output text|json]
      hostwright state integrity [--state-db <path>] [--json|--output text|json]
      hostwright state backup [--state-db <path>] [--json|--output text|json]
      hostwright state backups [--state-db <path>] [--json|--output text|json]
      hostwright state restore --backup <id> --dry-run [--state-db <path>] [--json|--output text|json]
      hostwright state restore --backup <id> --confirm-restore <token> [--state-db <path>] [--json|--output text|json]
      hostwright state repair --dry-run [--state-db <path>] [--json|--output text|json]
      hostwright state repair --confirm-repair <token> [--state-db <path>] [--json|--output text|json]
      hostwright state recover [--state-db <path>] [--json|--output text|json]
      hostwright state retention <manifest> [--state-db <path>] [--json|--output text|json]
      hostwright state compact <manifest> --dry-run [--state-db <path>] [--json|--output text|json]
      hostwright state compact <manifest> --confirm-compact <token> --evaluated-at <RFC3339> [--state-db <path>] [--json|--output text|json]
      hostwright secret create <keychain-reference> [--state-db <path>] [--json|--output text|json]
      hostwright secret update <keychain-reference> [--state-db <path>] [--json|--output text|json]
      hostwright secret list [--json|--output text|json]
      hostwright secret check <keychain-reference> [--json|--output text|json]
      hostwright secret delete <keychain-reference> [--state-db <path>] [--json|--output text|json]
      hostwright registry login <registry> --username <name> [--state-db <path>] [--json|--output text|json]
      hostwright registry logout <registry> [--state-db <path>] [--json|--output text|json]
      hostwright registry status <registry> [--repository <name> [--action pull|push]...] [--json|--output text|json]
      hostwright registry referrers discover|fetch <registry> --repository <name> --subject <digest> [--artifact-type <media-type>] [--offline] [--state-db <path>] [--json|--output text|json]
      hostwright registry referrers publish <discovery-uuid> --target-server <registry> --target-repository <name> [--state-db <path>] [--json|--output text|json]
      hostwright registry referrers copy <registry> --repository <name> --subject <digest> [--artifact-type <media-type>] --target-server <registry> --target-repository <name> [--state-db <path>] [--json|--output text|json]
      hostwright registry referrers retain <discovery-uuid> --owner <id> --expires-at <timestamp> [--state-db <path>] [--json|--output text|json]
      hostwright registry referrers release <lease-uuid> --fencing-token <uuid> [--state-db <path>] [--json|--output text|json]
      hostwright registry referrers status <discovery-uuid> [--state-db <path>] [--json|--output text|json]
      hostwright registry referrers prune <discovery-uuid> --digest <digest> [--confirm-plan <sha256>] [--state-db <path>] [--json|--output text|json]
      hostwright registry referrers resume <operation-group-uuid> --confirm-plan <sha256> [--state-db <path>] [--json|--output text|json]
      hostwright registry trust verify <discovery-uuid> --manifest <path> --subject-manifest <absolute-path> --cosign <absolute-path> [--service <name>] [--state-db <path>] [--json|--output text|json]
      hostwright registry trust status <manifest-path> [--service <name>] [--state-db <path>] [--json|--output text|json]
      hostwright registry trust grant-exception <absolute-approval-path> --manifest <path> [--state-db <path>] [--json|--output text|json]
      hostwright registry trust revoke-exception <exception-uuid> [--state-db <path>] [--json|--output text|json]
      hostwright registry sbom generate <absolute-oci-archive> --manifest <absolute-path> [--service <name>] --server <registry> --repository <name> --format spdx-json|cyclonedx-json [--provenance-descriptor-digest <digest> --provenance-referrer-digest <digest>] [--state-db <path>] [--json|--output text|json]
      hostwright registry sbom ingest <discovery-uuid> --manifest <absolute-path> [--service <name>] [--state-db <path>] [--json|--output text|json]
      hostwright registry sbom query <absolute-manifest-path> [--service <name>] [--state-db <path>] [--json|--output text|json]
      hostwright registry sbom export <absolute-manifest-path> [--service <name>] --format spdx-json|cyclonedx-json --output-path <absolute-new-path> [--state-db <path>] [--json|--output text|json]
      hostwright registry sbom resume <operation-group-uuid> --confirm-plan <sha256> [--state-db <path>] [--json|--output text|json]
      hostwright registry vulnerability evaluate <discovery-uuid> --digest <report-referrer-digest> --manifest <absolute-path> --cosign <absolute-path> [--service <name>] [--state-db <path>] [--json|--output text|json]
      hostwright registry vulnerability status <absolute-manifest-path> [--service <name>] [--state-db <path>] [--json|--output text|json]
      hostwright registry vulnerability grant-exception <absolute-approval-path> --manifest <absolute-path> [--state-db <path>] [--json|--output text|json]
      hostwright registry vulnerability revoke-exception <exception-uuid> [--state-db <path>] [--json|--output text|json]
      hostwright registry vulnerability resume <operation-group-uuid> --confirm-plan <sha256> [--state-db <path>] [--json|--output text|json]
      hostwright registry provenance generate <absolute-oci-archive> --record <absolute-build-record> --manifest <absolute-path> [--service <name>] --server <registry> --repository <name> --signer <id> --signing-key-ref <typed-secret-reference> [--state-db <path>] [--json|--output text|json]
      hostwright registry provenance verify <discovery-uuid> --digest <provenance-referrer-digest> --manifest <absolute-path> [--service <name>] [--state-db <path>] [--json|--output text|json]
      hostwright registry provenance status <absolute-manifest-path> [--service <name>] [--state-db <path>] [--json|--output text|json]
      hostwright registry provenance resume <operation-group-uuid> --confirm-plan <sha256> [--signing-key-ref <typed-secret-reference>] [--state-db <path>] [--json|--output text|json]
      hostwright image inspect <reference>... [--runtime-provider auto|apple-cli|containerization] [--json|--output text|json]
      hostwright volume list [--project <id>] [--state-db <path>] [--json|--output text|json]
      hostwright volume inspect <volume-uuid> [--state-db <path>] [--json|--output text|json]
      hostwright volume capacity|health [--state-db <path>] [--json|--output text|json]
      hostwright volume recover <volume-uuid> --idempotency-key <key> [--state-db <path>] [--json|--output text|json]
      hostwright volume delete <volume-uuid> (--dry-run|--confirm-plan <sha256>) [--state-db <path>] [--json|--output text|json]
      hostwright volume prune (--dry-run|--confirm-plan <sha256>) [--state-db <path>] [--json|--output text|json]
      hostwright volume snapshot create|list|inspect|retain|export|restore|delete ...
      hostwright volume backup create|list|inspect|verify|retain|restore|delete ...
      hostwright daemon status [--json|--output text|json]
      hostwright daemon install --daemon-executable <absolute-hostwrightd> --config <absolute-hostwright.yaml> [--json|--output text|json]
      hostwright daemon validate|bootstrap|bootstrap-identities|start|stop|kickstart|rollback|disable|repair|uninstall [--json|--output text|json]
      hostwright daemon upgrade --daemon-executable <absolute-hostwrightd> --config <absolute-hostwright.yaml> [--json|--output text|json]
      hostwright restart-budget status [--project <project-id>] [--state-db <path>] [--json|--output text|json]
      hostwright restart-budget release --project <project-id> --service <name> --confirm-hold <sha256> [--state-db <path>] [--json|--output text|json]
      hostwright maintenance preview <manifest> --action <create|start|restart|update|remove>... [--at <RFC3339-UTC>] [--json|--output text|json]
      hostwright maintenance status [--project <project-id>] [--state-db <path>] [--json|--output text|json]
      hostwright maintenance cancel --project <project-id> --confirm-deferral <sha256> [--state-db <path>] [--json|--output text|json]
      hostwright maintenance override --project <project-id> --confirm-deferral <sha256> --reason <text> [--state-db <path>] [--json|--output text|json]
      hostwright ownership status [--project <project-id>] [--state-db <path>] [--json|--output text|json]
      hostwright ownership handoff --group <uuid> --confirm-plan <sha256> --confirm-fence <uuid> --from-controller <id> --from-expiry <RFC3339-UTC> --to-controller resume|rollback --lease-seconds <1-900> [--state-db <path>] [--json|--output text|json]
      hostwright image pull|push <reference> [--platform linux/arm64|linux/amd64] [--offline] [--progress none|plain] [--state-db <path>] [--runtime-provider auto|apple-cli|containerization] [--json|--output text|json]
      hostwright image tag <source> <target> [--state-db <path>] [--runtime-provider auto|apple-cli|containerization] [--json|--output text|json]
      hostwright image load --input <absolute-path> --reference <expected-reference>... [--state-db <path>] [--runtime-provider auto|apple-cli|containerization] [--json|--output text|json]
      hostwright image save <reference>... --output <absolute-path> [--platform linux/arm64|linux/amd64] [--state-db <path>] [--runtime-provider auto|apple-cli|containerization] [--json|--output text|json]
      hostwright image build --context <absolute-path> [--file <absolute-path>] --tag <reference> [--platform linux/arm64|linux/amd64] [--offline] [--no-cache] [--state-db <path>] [--runtime-provider auto|apple-cli|containerization] [--json|--output text|json]
      hostwright image delete <reference>... [--state-db <path>] [--runtime-provider auto|apple-cli|containerization] [--json|--output text|json]
      hostwright image prune [--dry-run|--confirm-plan <sha256>] [--maximum-bytes <bytes> --target-bytes <bytes>] [--retain-seconds <0-31536000>] [--max-delete <1-256>] [--state-db <path>] [--runtime-provider auto|apple-cli|containerization] [--json|--output text|json]
      hostwright image cache status [--maximum-bytes <bytes>] [--state-db <path>] [--runtime-provider auto|apple-cli|containerization] [--json|--output text|json]
      hostwright image cache pin|unpin <managed-reference> [--state-db <path>] [--runtime-provider auto|apple-cli|containerization] [--json|--output text|json]
      hostwright migrate preview <path> [--json|--output text|json]
      hostwright init
      hostwright cluster init [--json | --output text|json]
      \(ClusterSecretPolicyOptions.usage)
    \(ClusterWorkerJoinCommand.nodeHelpText)
      hostwright import-stack <path> [--output text|json] [--team-profile <path>]
      hostwright export-stack <manifest> [--output text|json]
      hostwright plan-stack-update <current> <desired> [--output text|json]
      hostwright validate [path] [--team-profile <path>]
      hostwright plan [path] [--output text|json] [--team-profile <path>]
      hostwright status [path] [--state-db <path>] [--output text|json] [--runtime-provider auto|apple-cli|containerization]
      hostwright apply [path] [--state-db <path>] --confirm-plan <hash> [--runtime-provider auto|apple-cli|containerization] [--team-profile <path> --approval-record <path>]
      hostwright scheduler status|plan|simulate|explain|apply|release (--request <path>|--stdin) [--json|--output text|json]
      hostwright up [path] [--service <name>] [--state-db <path>] (--dry-run|--confirm-plan <hash>) [--runtime-provider auto|apple-cli|containerization] [--timeout <seconds>] [--parallelism <1-32>] [--json|--output text|json]
      hostwright down [path] [--service <name>] [--state-db <path>] (--dry-run|--confirm-plan <hash>) [--runtime-provider auto|apple-cli|containerization] [--timeout <seconds>] [--parallelism <1-32>] [--json|--output text|json]
      hostwright run [path] --service <name> [--state-db <path>] (--dry-run|--confirm-plan <hash>) [--runtime-provider auto|apple-cli|containerization] [--timeout <seconds>] [--parallelism <1-32>] [--json|--output text|json]
      hostwright start [path] [--service <name>] [--state-db <path>] (--dry-run|--confirm-plan <hash>) [--runtime-provider auto|apple-cli|containerization] [--timeout <seconds>] [--parallelism <1-32>] [--json|--output text|json]
      hostwright stop [path] [--service <name>] [--state-db <path>] (--dry-run|--confirm-plan <hash>) [--runtime-provider auto|apple-cli|containerization] [--timeout <seconds>] [--parallelism <1-32>] [--json|--output text|json]
      hostwright restart [path] [--service <name>] [--state-db <path>] (--dry-run|--confirm-plan <hash>) [--runtime-provider auto|apple-cli|containerization] [--timeout <seconds>] [--parallelism <1-32>] [--json|--output text|json]
      hostwright rm [path] [--service <name>] [--state-db <path>] (--dry-run|--confirm-plan <hash>) [--runtime-provider auto|apple-cli|containerization] [--timeout <seconds>] [--parallelism <1-32>] [--json|--output text|json]
      hostwright update [path] [--service <name>] [--state-db <path>] (--dry-run|--confirm-plan <hash>) [--runtime-provider auto|apple-cli|containerization] [--timeout <seconds>] [--parallelism <1-32>] [--json|--output text|json]
      hostwright exec <service> [--manifest <path>] [--state-db <path>] [--runtime-provider <auto|apple-cli|containerization>] [--timeout <seconds>] [--tty|--no-tty] [--no-stdin] [--json|--output text|json] -- <command> [args...]
      hostwright attach <service> [--manifest <path>] [--state-db <path>] [--runtime-provider <auto|apple-cli|containerization>] [--timeout <seconds>] [--tty|--no-tty] [--no-stdin] [--output text]
      hostwright copy (<absolute-host-path> <service:/absolute/container/path>|<service:/absolute/container/path> <absolute-host-path>) [--manifest <path>] [--state-db <path>] [--runtime-provider <auto|apple-cli|containerization>] [--timeout <seconds>] [--json|--output text|json]
      hostwright export <service> <absolute-destination-path> [--manifest <path>] [--state-db <path>] [--runtime-provider <auto|apple-cli|containerization>] [--timeout <seconds>] [--json|--output text|json]
      hostwright inspect <service> [--manifest <path>] [--state-db <path>] [--runtime-provider <auto|apple-cli|containerization>] [--timeout <seconds>] [--json|--output text|json]
      hostwright stats <service> [--manifest <path>] [--state-db <path>] [--runtime-provider <auto|apple-cli|containerization>] [--timeout <seconds>] [--json|--output text|json]
      hostwright logs <service> [path] [--tail <n>] [--follow] [--runtime-provider <auto|apple-cli|containerization>] [--timeout <seconds>] [--state-db <path>] [--output <text|json>]
      hostwright events [--state-db <path>] [--project <name>] [--type <event>] [--service <name>] [--severity info|warning|error] [--limit <1...1000>] [--sort asc|desc] [--cursor beginning|<token>] [--watch] [--timeout <1...300>] [--output text|json]
      hostwright cluster events [--state-db <path>] [--type <event>] [--limit <1...1000>] [--cursor beginning|<token>] [--output text|json]
      hostwright recovery [--state-db <path>] [--project <name>] [--output text|json]
      hostwright recovery resume --group <uuid> --confirm-plan <hash> [--timeout <seconds>] [--state-db <path>] [--project <name>] [--output text|json]
      hostwright recovery rollback --group <uuid> --confirm-plan <hash> [--timeout <seconds>] [--state-db <path>] [--project <name>] [--output text|json]
      hostwright cleanup [path] [--state-db <path>] --dry-run [--team-profile <path>]
      hostwright cleanup [path] [--state-db <path>] --confirm-cleanup <token> [--team-profile <path> --approval-record <path>]
      hostwright diagnostics [--state-db <path>] --bundle <path> [--project <name>] [--manifest <path>]
      hostwright diagnostics support status [--state-db <path>] [--output text|json]
      hostwright diagnostics support preview [--state-db <path>] [--project <name>] [--manifest <path>] [--output text|json]
      hostwright diagnostics support create [--state-db <path>] [--project <name>] [--manifest <path>] --output-path <absolute-new-path> --confirm-preview <sha256> [--encrypt-recipient <keychain-certificate-reference>] [--output text|json]
      hostwright diagnostics support delete [--state-db <path>] --bundle <absolute-path> --confirm-bundle <sha256> [--output text|json]
      hostwright diagnostics support recover [--state-db <path>] [--output text|json]
      hostwright benchmark --image <local-image> --samples <3-10> --report <path> --source-commit <40-hex> --source-dirty <true|false> --expected-container-version <version> [--attended-sleep-wake-seconds <15-300>] --confirm-live
      hostwright extension check --declaration <absolute-path> --executable <absolute-path> [--output text|json]
      hostwright extension list [--identifier <id>] [--output text|json]
      hostwright extension status (--identifier <id>|--digest <sha256>) [--output text|json]
      hostwright extension (discover|install|update) --source <absolute-directory|https-url> --signer <configured-id> [--output text|json]
      hostwright extension activate --digest <sha256> [--expected-activation-generation <n>] [--output text|json]
      hostwright extension rollback --identifier <id> [--expected-activation-generation <n>] [--output text|json]
      hostwright extension revoke --revocation-id <id> --target-kind package|signer --target <digest|signer> --reason <reason> [--output text|json]
      hostwright extension quarantine --quarantine-id <id> --digest <sha256> --reason-code <code> --detail-digest <sha256> [--output text|json]
      hostwright extension uninstall --digest <sha256> --expected-generation <n> [--output text|json]
      hostwright doctor [--state-db <path>] [--json|--output text|json]

    Most commands are read-only. capabilities reports tested maturity without probing or mutating the host.
    runtime providers negotiates immutable provider capabilities without changing runtime or state.
    paths reports the resolved macOS-native layout and override origin without creating files.
    state integrity performs SQLite, foreign-key, migration, schema-object, and logical contract checks.
    state backup uses SQLite's online backup API and publishes only a verified private catalog entry.
    state restore and repair require a dry-run token bound to the exact state fingerprint and planned effects.
    state repair clears only reconstructible runtime-observation and health projections; it never invents authoritative state.
    state recover completes or rolls back a journaled maintenance operation before ordinary state access resumes.
    state retention reports bounded class, hold, recovery-horizon, and pressure decisions without mutation.
    state compact requires an exact dry-run token, creates a verified backup, and deletes only revalidated eligible records.
    secret create and update read values only from stdin or an attended no-echo TTY; command arguments, output, and state contain metadata only.
    registry login reads its secret through the same protected input boundary and persists only an exact endpoint-bound Hostwright Keychain item. status also supports guarded Docker and OCI credential stores and never emits credentials.
    registry referrers discovers, verifies, caches, copies, publishes, retains, recovers, and exactly cleans opaque subject-bound OCI artifacts. Offline reads use only complete verified cache records; prune requires exact Hostwright ownership, no active lease, and plan confirmation.
    registry trust verifies exact digest-bound Sigstore v0.3 bundles with a safe cosign v3 verifier, records immutable evidence, reports policy status, and manages exact time-bounded exceptions. Credentials never enter verifier argv, logs, diagnostics, or state.
    registry sbom generates, ingests, queries, exports, and recovers exact digest-bound SPDX or CycloneDX image evidence.
    registry vulnerability verifies signed reports, records explainable exact-digest decisions, applies only exact time-bounded approvals, and revalidates policy before lifecycle or recovery effects.
    registry provenance generates and verifies exact-image DSSE-wrapped in-toto/SLSA v1 build attestations, persists immutable Gate 6 graph evidence, and resolves signing keys only through typed secret-provider references.
    image mutations use the Apple CLI provider, durable intent, structured post-operation digest verification, exact ownership, and exact rollback/cleanup. Containerization image mutations report unavailable before effects.
    recovery inspects durable lifecycle groups; resume and rollback require the exact group UUID and persisted plan hash.
    migrate preview validates and prints an in-memory v1/v2-to-v3 conversion; it never writes the source file.
    init writes hostwright.yaml only when absent.
    import-stack reads a narrow safe stack-file subset and prints converted hostwright.yaml; it does not write files, observe runtime, or imply Compose parity.
    export-stack prints canonical Compose for the exact representable Hostwright subset. plan-stack-update compares two manifests and prints a deterministic read-only Compose update plan. Neither command writes files, resolves state, or observes or mutates runtime.
    CLI plan output is deterministic but does not perform live runtime observation.
    Apply is a compatibility entry point for an exact confirmed up lifecycle plan. Generate its hash with up --dry-run; execution uses the same durable DAG and saga as up.
    Lifecycle dry-runs emit deterministic plans; confirmed up, down, run, start, stop, restart, rm, and update executions emit deterministic per-resource outcomes. Every lifecycle command supports --json or --output json.
    Cleanup deletes only exact cleanup-eligible Hostwright-owned stopped/created/exited containers after dry-run token confirmation.
    Diagnostics-v1 remains a local redacted JSON export. Support bundles add bounded preview, confirmation-bound local creation, optional Keychain CMS encryption, durable recovery, and exact receipt-proven deletion. Neither workflow uploads telemetry.
    JSON output is supported for capabilities, paths, migrate preview, restart-budget, maintenance, ownership, metrics, traces, support bundles, every state, secret, registry, image, and extension subcommand, import-stack, export-stack, plan-stack-update, plan, status, every lifecycle command, events, recovery, doctor, and errors when --json or --output json is present.
    Team profiles and approvals are loaded only from explicit local paths. Profile-aware mutations require an approval bound to the exact profile, manifest, and plan or cleanup token.
    Benchmark runs are explicit local hardware evidence. They refuse image pulls and broad cleanup, use bounded disposable Hostwright-owned resources, and write only the requested non-existing report path.
    Extension check executes one reviewed-local protocol handshake from explicit absolute paths. The protocol grants no Hostwright capability, but the reviewed executable still has the invoking macOS account's ambient privileges; it is not sandboxed.
    Extension lifecycle commands use only the authenticated persistent Control API. Signed packages are explicit-source, compatibility-checked, immutable and digest-addressed; activation health-checks the WASI or XPC provider, and cleanup is ownership-ledger limited.

    Examples:
      hostwright plan --output json
      hostwright runtime providers --json
      hostwright import-stack compose.yaml --output json
      hostwright export-stack hostwright.yaml --output json
      hostwright plan-stack-update current.yaml desired.yaml --output json
      hostwright paths --json
      hostwright state integrity --json
      hostwright state backup --json
      hostwright state backups --json
      hostwright state retention hostwright.yaml --json
      hostwright status --output json
      hostwright events --project api-local --output json
      hostwright recovery --output json
      hostwright diagnostics --bundle ./hostwright-diagnostics.json
      hostwright diagnostics support preview --output json
      hostwright benchmark --image docker.io/library/python:alpine --samples 3 --report /tmp/hostwright-benchmark.json --source-commit 0123456789012345678901234567890123456789 --source-dirty true --expected-container-version 1.0.0 --confirm-live
      hostwright extension check --declaration /tmp/extension.json --executable /tmp/extension --output json
      hostwright doctor --output json

    """
}
