#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/Resources"
cp Resources/claude_aliases.json "$work/Resources/"
# Test the production profile model without launching SwiftUI or touching preferences.
sed '/^\/\/ MARK: - Log Types/,$d' ClaudexDualApp.swift > "$work/main.swift"
cat >> "$work/main.swift" <<'SWIFT'
let catalog = ConfigProfile.aliasCatalog
precondition(catalog.count == 4)
let ids = catalog.flatMap { [$0.current] + $0.previous }
precondition(Set(ids).count == ids.count)
var p = ConfigProfile.makeDefault()
p.modelMappingNames = "claude-sonnet-4-6, claude-opus-4-7, claude-fable-5, claude-haiku-4-5"
precondition(Set(p.effectiveModelMappingNames) == Set(catalog.map(\.current)))
for entry in catalog {
    for old in entry.previous {
        let row = ModelMapping(role: entry.role, displayName: old, requestModel: "target", supportsOneMillion: true)
        p.modelMappings = [row]
        let updated = p.effectiveModelMappings
        precondition(p.effectiveModelMappingTargets[old] == "target")
        precondition(p.effectiveModelMappingTargets[entry.current] == "target")
        precondition(p.effectiveOneMillionModels == [entry.current])
        precondition(!p.effectiveModelMappingNames.contains(old))
        precondition(ConfigProfile.updatingAliases(updated, fillEmpty: true) == updated)
        var custom = row
        custom.role = "extra"
        custom.requestModel = "override"
        p.modelMappings = [row, custom]
        precondition(p.effectiveModelMappingTargets[old] == "override")
        custom.displayName = entry.current
        precondition(ConfigProfile.updatingAliases([row, custom], fillEmpty: true) == [row, custom])
        var editable = row
        editable.displayName = "custom-name"
        precondition(ConfigProfile.updatingAliases([editable], fillEmpty: true) == [editable])
        editable.displayName = ""
        precondition(ConfigProfile.updatingAliases([editable], fillEmpty: true)[0].displayName == entry.current)
        precondition(ConfigProfile.updatingAliases([editable], fillEmpty: false) == [editable])
    }
}
let legacyRow = #"{"role":"Sonnet","displayName":"claude-sonnet-5-5","requestModel":"sensenova/sensenova-6.9-flash","supportsOneMillion":false}"#
var row = try JSONDecoder().decode(ModelMapping.self, from: Data(legacyRow.utf8))
precondition(row.mapReasoningEffort == nil && row.mapsReasoningEffortByDefault)
row.mapReasoningEffort = false
let encoded = try JSONEncoder().encode(row)
let restored = try JSONDecoder().decode(ModelMapping.self, from: encoded)
precondition(restored.mapReasoningEffort == false)
var custom = ModelMapping(role: "Custom", displayName: "claude-sonnet-5", requestModel: "example-model", supportsOneMillion: false)
precondition(!custom.mapsReasoningEffortByDefault)
custom.mapReasoningEffort = true
let fallback = ModelMapping(role: "Subagent", displayName: "", requestModel: "example-model", supportsOneMillion: false,
                            mapReasoningEffort: true)
p.modelMappings = [restored, custom, fallback]
precondition(p.reasoningEffortOverrides["claude-sonnet-5-5"] == false)
precondition(p.reasoningEffortOverrides["claude-sonnet-4-6"] == false)
precondition(p.reasoningEffortOverrides["claude-sonnet-5"] == true)
precondition(p.fallbackReasoningEffortOverride == true)
print("Verified \(catalog.count) roles and \(ids.count - catalog.count) historical aliases")
SWIFT
swiftc -module-cache-path /private/tmp/claude-dual-swift-module-cache "$work/main.swift" -o "$work/check"
"$work/check"
