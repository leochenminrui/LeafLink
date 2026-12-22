#!/bin/bash
# Integration test. Exercises native PDFKit and Tectonic without network or an Overleaf account.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd -P)
scratch=$(mktemp -d "${TMPDIR:-/tmp}/leaflink-typeset.XXXXXXXX")
trap 'rm -rf -- "$scratch"' EXIT
paper="$scratch/论文 样例"
mkdir -p "$paper/sections"
cat > "$paper/main.tex" <<'TEX'
\documentclass{article}
\begin{document}
\input{sections/results}
\end{document}
TEX
cat > "$paper/sections/results.tex" <<'TEX'
\section{Results} Local test $x^2 + y^2 = 1$.
TEX
cat > "$paper/broken.tex" <<'TEX'
\documentclass{article}
\begin{document}
\NoSuchCommand
\end{document}
TEX
cat > "$scratch/Test.swift" <<'SWIFT'
import Foundation
import PDFKit

@main struct Test {
    @MainActor static func main() async throws {
        let folder = CommandLine.arguments[1]
        let cache = URL(fileURLWithPath: CommandLine.arguments[2])
        let suite = "local.leaflink.test." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite) }

        func model() -> TypesetModel {
            let item = TypesetModel(cache: cache, defaults: prefs)
            item.load(folder)
            item.offline = true
            return item
        }
        func run(_ item: TypesetModel) async throws {
            item.build()
            for _ in 0..<300 {
                if !item.busy { return }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            item.cancel()
            fatalError("Typesetting timed out")
        }
        let item = model()
        guard item.compiler == "tectonic", FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec") else {
            print("SKIP: offline integration test requires Tectonic and sandbox-exec.")
            return
        }
        precondition(item.selected == "main.tex", "Found \(item.files), selected \(item.selected) at \(folder)")
        try await run(item)
        if item.error.contains("离线缓存不完整") {
            print("SKIP: Tectonic needs a cached LaTeX bundle.")
            return
        }
        precondition(item.error.isEmpty, item.log + item.error)
        precondition(item.document?.pageCount == 1)
        precondition(item.document?.string?.contains("Local test") == true)
        let successfulPDF = item.pdfURL
        precondition(model().document?.pageCount == 1)
        item.select("broken.tex")
        precondition(model().selected == "broken.tex")
        try await run(item)
        precondition(item.error.contains("broken.tex:3"), item.log)
        precondition(item.document == nil)
        item.select("main.tex")
        let main = URL(fileURLWithPath: folder).appendingPathComponent("main.tex")
        let broken = try Data(contentsOf: main.deletingLastPathComponent().appendingPathComponent("broken.tex"))
        try broken.write(to: main, options: .atomic)
        try await run(item)
        precondition(item.error.contains("main.tex:3"))
        precondition(item.document?.pageCount == 1 && item.pdfURL == successfulPDF)
        item.build()
        item.cancel()
        while item.busy { try await Task.sleep(nanoseconds: 50_000_000) }
        precondition(item.status == "已取消")
        precondition(model().document?.pageCount == 1)
        print("Passed: main file, nested input, PDFKit text, reopen, diagnostics, recovery, cancel")
    }
}
SWIFT
swiftc -parse-as-library -target "$(uname -m)-apple-macosx13.0" "$root/mac/Language.swift" "$root/mac/Typeset.swift" "$scratch/Test.swift" -o "$scratch/Test"
"$scratch/Test" "$paper" "$scratch/Cache"
[[ $(find "$paper" -type f | wc -l) -eq 3 ]]
