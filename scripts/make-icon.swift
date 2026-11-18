import AppKit

guard CommandLine.arguments.count == 3 else {
    fputs("Usage: swift scripts/make-icon.swift <1024px PNG> <output.icns>\n", stderr)
    exit(1)
}

let source = CommandLine.arguments[1]
let output = CommandLine.arguments[2]
guard let data = try? Data(contentsOf: URL(fileURLWithPath: source)),
      let bitmap = NSBitmapImageRep(data: data),
      bitmap.pixelsWide == 1024, bitmap.pixelsHigh == 1024 else {
    fputs("App icon must be a readable 1024 × 1024 PNG: \(source)\n", stderr)
    exit(1)
}

let work = FileManager.default.temporaryDirectory.appendingPathComponent("rope-icon-\(UUID().uuidString)")
let iconset = work.appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: work) }

func run(_ executable: String, _ arguments: [String]) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "RopeIcon", code: Int(process.terminationStatus),
                      userInfo: [NSLocalizedDescriptionKey: "\(executable) failed"])
    }
}

// Match Usage Overlay's PNG → ten standard macOS icon sizes → ICNS pipeline.
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = String(size * scale)
        let suffix = scale == 2 ? "@2x" : ""
        let target = iconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        try run("/usr/bin/sips", ["-z", pixels, pixels, source, "--out", target.path])
    }
}
try run("/usr/bin/iconutil", ["-c", "icns", iconset.path, "-o", output])
