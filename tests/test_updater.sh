#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# Compile the production script generator without starting the desktop app.
{
  echo 'import Foundation'
  echo 'enum Generator {'
  sed -n '/^    fileprivate nonisolated static func replacementScript(/,/^    }$/p; /^    private nonisolated static func shellQuoted(/,/^    }$/p' ClaudexDualApp.swift
  cat <<'SWIFT'
}
let root = URL(fileURLWithPath: CommandLine.arguments[1])
print(Generator.replacementScript(destination: root.appendingPathComponent("App's Name.app"),
                                  stagedApp: root.appendingPathComponent("work/new.app"),
                                  work: root.appendingPathComponent("work"),
                                  installer: root.appendingPathComponent("update.dmg"),
                                  parentPID: Int32(CommandLine.arguments[2])!))
SWIFT
} > "$tmp/main.swift"
swiftc -module-cache-path /private/tmp/claude-dual-swift-module-cache "$tmp/main.swift" -o "$tmp/gen"
cat > "$tmp/open" <<'SH'
#!/bin/bash
if [[ $1 == -n ]]; then
  version=$(cat "$2/version") || exit 1
  echo "$version" >> "$LOG"
  [[ $CASE != launch_failed || $version != new ]]
else
  [[ $1 == */update.dmg ]] || exit 1
  echo manual >> "$LOG"
fi
SH
chmod +x "$tmp/open"
for CASE in success timeout copy_failed launch_failed; do
  root="$tmp/$CASE"
  dest="$root/App's Name.app"
  mkdir -p "$root/work/new.app" "$dest"
  echo old > "$dest/version"
  echo new > "$root/work/new.app/version"
  pid=2147483647
  if [[ $CASE == timeout ]]; then pid=$$; fi
  if [[ $CASE == copy_failed ]]; then mv "$root/work/new.app" "$root/missing"; fi
  "$tmp/gen" "$root" "$pid" > "$root/install.sh"
  export CASE LOG="$root/log"
  rc=0
  PATH="$tmp:/usr/bin:/bin" bash "$root/install.sh" || rc=$?
  [[ ! -d "$root/work" ]]
  if [[ $CASE == success ]]; then
    [[ $rc == 0 && $(cat "$dest/version") == new && $(cat "$LOG") == new ]]
  else
    [[ $rc == 1 && $(cat "$dest/version") == old ]]
    case "$CASE" in
      timeout) [[ $(cat "$LOG") == manual ]] ;;
      copy_failed) [[ $(cat "$LOG") == $'old\nmanual' ]] ;;
      launch_failed) [[ $(cat "$LOG") == $'new\nold\nmanual' ]] ;;
    esac
  fi
  echo "PASS $CASE"
done
