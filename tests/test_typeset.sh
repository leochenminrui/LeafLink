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
cat > "$paper/incomplete.tex" <<'TEX'
\documentclass{article}
\begin{document}
\input{missing-file.tex}
\end{document}
TEX
# Stand-in for a slow initial package download. All it does is print messages
# and wait for the test to acknowledge the live update. No network calls.
cat > "$scratch/tectonic" <<'SH'
#!/bin/sh
if [ "$1" = "--only-cached" ]; then
    echo "error: this bundle isn't cached" >&2
else
    echo 'note: loading tectonic-format-latex.tex'
    echo 'warning: main.tex:1: a non-fatal warning' >&2
    echo 'note: downloading article.cls' >&2
    for i in $(seq 1 100); do
        [ -e ../continue ] && break
        sleep 0.05
    done
    echo 'error: main.tex:3: ! LaTeX Error: File missing-file.tex not found.' >&2
fi
exit 1
SH
chmod +x "$scratch/tectonic"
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
        func finish(_ item: TypesetModel) async throws {
            for _ in 0..<300 {
                if !item.busy { return }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            item.cancel()
            fatalError("Typesetting timed out")
        }
        func run(_ item: TypesetModel) async throws {
            item.build()
            try await finish(item)
        }
        let scratch = cache.deletingLastPathComponent()
        let mock = TypesetModel(cache: cache, defaults: prefs, engines: [scratch.appendingPathComponent("tectonic")])
        mock.load(folder)
        mock.build()
        for _ in 0..<100 {
            if !mock.busy || mock.latestLine.contains("article.cls") { break }
            try await Task.sleep(nanoseconds: 40_000_000)
        }
        precondition(mock.busy && mock.latestLine == "note: downloading article.cls", mock.latestLine + mock.log)
        try Data().write(to: scratch.appendingPathComponent("continue"))
        try await finish(mock)
        precondition(mock.latestLine.isEmpty && mock.error.contains("missing-file.tex"), mock.error)
        precondition(mock.log.contains("tectonic-format-latex.tex") && mock.log.contains("article.cls"))
        print("Passed: live compiler output and missing input in online mode using a local stand-in")
        if FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec") {
            mock.offline = true
            try await run(mock)
            precondition(mock.error.contains("离线缓存不完整"), mock.error)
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
        item.select("incomplete.tex")
        try await run(item)
        precondition(item.error.contains("missing-file.tex"), item.log)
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
[[ $(find "$paper" -type f | wc -l) -eq 4 ]]
