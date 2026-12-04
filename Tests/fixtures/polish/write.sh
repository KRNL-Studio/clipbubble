#!/bin/zsh
# Regenerate on macOS after intentional changes to Polish rendering.
set -euo pipefail
setopt extended_glob
fixtures=${0:A:h}
root=${fixtures:h:h:h}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
cat > "$scratch/main.swift" <<'SWIFT'
import Foundation

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let source = PolishRenderFixtures.source()
for fixture in PolishRenderFixtures.cases() {
    guard let image = PolishRenderer.render(fixture.doc, source: source),
          let png = PolishRenderer.png(image) else { fatalError("Could not render \(fixture.name)") }
    try png.write(to: directory.appendingPathComponent(fixture.name + ".png"), options: .atomic)
}
SWIFT
swiftc -swift-version 5 "$root"/Sources/*.swift~*/main.swift "$fixtures/PolishRenderFixtures.swift" "$scratch/main.swift" -o "$scratch/write"
"$scratch/write" "$fixtures"
