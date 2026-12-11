#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/Resources"
cp Resources/claude_aliases.json "$work/Resources/"
# Exercise production persistence methods with throwaway defaults and files only.
python3 - "$work/main.swift" <<'PY'
import sys,pathlib
s=pathlib.Path('ClaudexDualApp.swift').read_text()
def part(a,b):
    i=s.index(a)
    return s[i:s.index(b,i)]
out=part('import SwiftUI','// MARK: - Log Types')+'''
let suite = "test.profiles." + UUID().uuidString
let defaults = UserDefaults(suiteName: suite)!
let legacy = UserDefaults(suiteName: suite + ".legacy")!
let root = Bundle.main.bundleURL.appendingPathComponent("storage")
defer {
    defaults.removePersistentDomain(forName: suite)
    legacy.removePersistentDomain(forName: suite + ".legacy")
}
final class Store {
    var profiles: [ConfigProfile] = []
    var activeProfileId: UUID?
    var proxyPort = 3456
    var codexProxyPort = 3460
    let codexDataDir = root.appendingPathComponent("CodexInstances/default").path
    let legacyDefaultsDomains: [String] = []
    let splitUICheckDefaultsDomain = suite + ".legacy"
'''
out+=part('    @Published private(set) var profileWarning:', '    private let defaults = UserDefaults.standard')
out+=part('    private let profilesKey =','    private let splitUICheckDefaultsDomain')
out+=part('    private let splitUICheckMigrationKey =','    private let legacyDefaultsDomains')
out+=part('    private func loadProfiles() {','    func addProfile(')
out+=part('    func activateProfile(id: UUID)', '    func duplicateProfile(')
out+='''    var selectedClient: ManagedClient = .claude
    var isInstanceRunning = false, isInstanceStarting = false, isInstanceStopping = false
    var isCodexInstanceRunning = false, isCodexInstanceStarting = false, isCodexInstanceStopping = false
    var selectedIsInstanceRunning: Bool { selectedClient == .claude ? isInstanceRunning : isCodexInstanceRunning }
    var writes: [ManagedClient: UUID] = [:]
    func saveConfigToDisk(for client: ManagedClient) -> Bool {
        writes[client] = activeProfileId
        return true
    }
    init() { loadProfiles() }
    func save() -> Bool { saveProfilesToDefaults() }
    var url: URL { archiveURL }
}
'''
pathlib.Path(sys.argv[1]).write_text(out)
PY
cat >> "$work/main.swift" <<'SWIFT'
let encoder = JSONEncoder()
let decoder = JSONDecoder()
let key = "ck.profiles"
let empty = Store()
precondition(defaults.object(forKey:key) == nil && !empty.profilesReadOnly)
var p = ConfigProfile.makeDefault()
p.name = "original"
p.codexModelCatalog = p.effectiveCodexModelCatalog
var row = try JSONSerialization.jsonObject(with: encoder.encode(p)) as! [String:Any]
var catalog = row["codexModelCatalog"] as! [[String:Any]]
precondition(catalog[0]["reasoningLevel"] as? String == "")
catalog[0].removeValue(forKey:"reasoningLevel")
row["codexModelCatalog"] = catalog
let from140 = try JSONSerialization.data(withJSONObject:[row])
defaults.set(from140,forKey:key)
let store = Store()
precondition(store.profiles.first?.id == p.id && defaults.data(forKey:key) == from140)
struct OldRow: Decodable { let reasoningLevel: String }
let old = try decoder.decode([OldRow].self,from:encoder.encode(store.profiles[0].effectiveCodexModelCatalog))
precondition(old[0].reasoningLevel.isEmpty)
let dir = store.url.deletingLastPathComponent()
for i in 1...13 {
    store.profiles[0].name = "version-\(i)"
    precondition(store.save())
}
precondition(ProfileArchive.history(dir).count == 10)
var secret = p
secret.apiKey = "test-only-secret"
let redacted = try encoder.encode(ProfileArchive([secret],active:p.id))
precondition(!String(decoding:redacted,as:UTF8.self).contains(secret.apiKey))
defaults.removeObject(forKey:key)
let recovered = Store()
precondition(recovered.profiles.first?.name == "version-13" && defaults.object(forKey:key) == nil)
defaults.set(try encoder.encode([ConfigProfile.makeDefault()]),forKey:key)
precondition(Store().profiles.first?.name == "version-13")
precondition(!recovered.save() && recovered.profilesReadOnly)
let bad = Data("broken".utf8)
defaults.set(bad,forKey:key)
let locked = Store()
precondition(locked.profilesReadOnly && !locked.save() && defaults.data(forKey:key) == bad)
try FileManager.default.removeItem(at:dir)
let mixed = try JSONSerialization.data(withJSONObject:[row,NSNull(),["broken":true]])
defaults.set(mixed,forKey:key)
let partial = Store()
precondition(partial.profilesReadOnly && partial.profiles.count == 1 && !partial.save())
precondition(defaults.data(forKey:key) == mixed)
defaults.set(from140,forKey:key)
var other = ConfigProfile.makeDefault()
other.name = "legacy"
legacy.set(try encoder.encode([other]),forKey:key)
legacy.set(other.id.uuidString,forKey:"ck.activeProfileId")
let merged = Store()
precondition(merged.activeProfileId == other.id && merged.profiles.count == 2)
precondition(Store().profiles.count == 2 && ProfileArchive.history(dir).count == 1)
merged.isCodexInstanceRunning = true
merged.activateProfile(id:p.id)
precondition(merged.activeProfileId == p.id && Store().activeProfileId == p.id)
precondition(merged.writes == [.claude:p.id])
merged.selectedClient = .codex
precondition(merged.selectedNeedsProfileRestart)
defaults.set(UUID().uuidString,forKey:"ck.activeProfileId")
merged.activateProfile(id:other.id)
precondition(merged.activeProfileId == p.id && merged.profilesReadOnly)
try bad.write(to:store.url)
let damaged = Store()
precondition(damaged.profilesReadOnly && !damaged.save())
let stillBad = try Data(contentsOf:store.url)
precondition(stillBad == bad)
print("PASS profiles: compatibility, startup, history, redaction, recovery, conflicts, corruption, migration")
SWIFT
swiftc -module-cache-path /private/tmp/claude-dual-swift-module-cache "$work/main.swift" -o "$work/check"
"$work/check"
