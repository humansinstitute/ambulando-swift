#!/bin/zsh
set -eu
cd "$(dirname "$0")/../.."
dir=$(mktemp -d)
trap 'rm -r -- "$dir"' EXIT
python3 - "$dir/sample.wav" <<'PYTHON'
import math, struct, wave, sys
with wave.open(sys.argv[1], 'wb') as stream:
    stream.setparams((1, 2, 44100, 0, 'NONE', 'NONE'))
    tone = b''.join(struct.pack('<h', int(10000 * math.sin(i * 2 * math.pi * 440 / 44100))) for i in range(44100))
    for _ in range(120):
        stream.writeframes(tone)
PYTHON
cat > "$dir/check.swift" <<'SWIFT'
import Foundation
import AVKit
import UniformTypeIdentifiers
struct TransferResource: Sendable {
    let bytes: Data
    var size: Int { bytes.count }
    func read(_ range: Range<Int>) async throws -> Data {
        guard range.count <= 1 << 20 else { throw URLError(.dataLengthExceedsMaximum) }
        print("request", range)
        return bytes.subdata(in: range)
    }
}
SWIFT
sed -n '/^@MainActor private final class MediaLoader:/,/^}$/p' Ambulando/Views/FilesViews.swift >> "$dir/check.swift"
cat >> "$dir/check.swift" <<'SWIFT'
@main struct Check {
    @MainActor static func main() async throws {
        let resource = try TransferResource(bytes: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]), options: .mappedIfSafe))
        let loader = MediaLoader(resource: resource, type: CommandLine.arguments[2])
        defer { loader.stop() }
        let player = loader.player!
        player.isMuted = true
        player.play()
        for _ in 0..<150 {
            try await Task.sleep(for: .milliseconds(100))
            if player.currentTime().seconds > 0.1 { break }
            if player.currentItem?.status == .failed { print("failed", player.currentItem!.error as Any); exit(2) }
        }
        guard player.currentTime().seconds > 0.1 else { print("no playback"); exit(3) }
        let seek = await player.seek(to: CMTime(seconds: 90, preferredTimescale: 44100), toleranceBefore: .zero, toleranceAfter: .zero)
        try await Task.sleep(for: .milliseconds(600))
        print("seek",seek,player.currentTime().seconds)
        guard seek, player.currentTime().seconds > 90 else { exit(4) }
    }
}
SWIFT
swiftc -swift-version 6 -parse-as-library "$dir/check.swift" -o "$dir/check"
"$dir/check" "$dir/sample.wav" audio/wav
afconvert -f adts -d aac -b 64000 "$dir/sample.wav" "$dir/sample.aac"
"$dir/check" "$dir/sample.aac" audio/aac
