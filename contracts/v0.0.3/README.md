# v0.0.3 contract fixtures

- `versions.json` records the product version, release target, and public contract versions. Control API major version 2 reports revision 2.3 alongside the separately versioned cluster protocol v1. The cluster state migrations start at schema v25 and the current schema is v28.
- `cluster-capability.json` records the exact experimental `multi-host.cluster` capability and its required evidence. The catalog keeps `multi-host.ha` unavailable.
- `node-list-control-request-v2.3.json` and `node-list-control-response-v2.3.json` show the read-only Control API exchange for `node list --json` with an empty roster. The [contract test](../../Tests/HostwrightDaemonTests/ClusterControlV23GoldenTests.swift) validates the CLI route and compares the response payload with the command's output from a fresh SQLite store.
- The [cluster link tests](../../Tests/HostwrightClusterTests/ClusterQUICLinkTests.swift) exercise the native v1 handshake and bounded frame decoder.

Historical [v0.0.2 fixtures](../v0.0.2/README.md) retain their original versions and wire shapes.
