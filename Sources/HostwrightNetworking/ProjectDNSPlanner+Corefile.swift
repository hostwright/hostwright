extension ProjectDNSPlanner {
    static func renderCorefile(
        zone: String,
        records: [ProjectDNSRecord],
        ttlSeconds: Int,
        negativeTTLSeconds: Int,
        upstreams: [String],
        hostAccessBindings: [ProjectDNSHostAccessBinding]
    ) -> String {
        var lines = [
            "\(zone):53 {",
            "    errors",
            "    reload 2s",
            "    hosts /dev/null \(zone) {"
        ]
        for record in records {
            lines.append("        \(record.address) \(record.name)")
        }
        lines.append(contentsOf: [
            "        ttl \(ttlSeconds)",
            "        no_reverse",
            "        reload 0s",
            "        fallthrough",
            "    }",
            // A hosts miss otherwise produces SERVFAIL. Keep private names inside this DNS container.
            "    forward . 127.0.0.1:1053",
            "    cache {",
            "        success 1024 \(ttlSeconds) 0",
            "        denial 1024 \(negativeTTLSeconds) 0",
            "    }",
            "}"
        ])

        lines.append(contentsOf: [
            "\(zone):1053 {",
            "    bind 127.0.0.1",
            "    template IN ANY {",
            "        rcode NXDOMAIN",
            "        authority \"\(zone). \(negativeTTLSeconds) IN SOA ns.\(zone). hostmaster.\(zone). 1 60 60 60 \(negativeTTLSeconds)\"",
            "    }",
            "}"
        ])

        let forwardTargets = upstreams.isEmpty
            ? "/etc/resolv.conf"
            : upstreams.joined(separator: " ")
        lines.append(contentsOf: [".:53 {", "    errors"])
        let hostAliases = hostAccessBindings.filter { $0.clusterTarget == nil }
        if !hostAliases.isEmpty {
            lines.append("    hosts /dev/null {")
            var renderedHosts = Set<String>()
            for binding in hostAliases {
                let record =
                    "\(binding.listenAddress)\u{0}\(binding.hostname)"
                if renderedHosts.insert(record).inserted {
                    lines.append(
                        "        \(binding.listenAddress) \(binding.hostname)"
                    )
                }
            }
            lines.append(contentsOf: [
                "        ttl \(ttlSeconds)",
                "        no_reverse",
                "        reload 0s",
                "        fallthrough",
                "    }"
            ])
        }
        lines.append(contentsOf: [
            "    forward . \(forwardTargets)",
            "    cache {",
            "        success 1024 \(ttlSeconds) 0",
            "        denial 1024 \(negativeTTLSeconds) 0",
            "    }",
            "}"
        ])
        return lines.joined(separator: "\n") + "\n"
    }
}
