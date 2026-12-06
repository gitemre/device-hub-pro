import CoreGraphics
@testable import DeviceHubProKit
import Foundation
import XCTest

final class AgentKitHelpersTests: XCTestCase {
    // MARK: - FrameImage upright rotation + resize + encode

    /// Builds a 2x3 RGBA frame with 6 distinct pixel colors so every quarter
    /// turn (`0, 1, 2, 3`) maps each corner uniquely and verifies exact parity
    /// with `TextureRotation.posedPoint`.
    private func makeTestFrame(rotation: Int) -> (frame: Frame, colors: [UInt32]) {
        // 2 wide x 3 tall:
        //   (0,0)=R  (1,0)=G
        //   (0,1)=B  (1,1)=Y
        //   (0,2)=C  (1,2)=M
        let pixels: [(UInt8, UInt8, UInt8, UInt8)] = [
            (255, 0, 0, 255),     // (0,0)
            (0, 255, 0, 255),     // (1,0)
            (0, 0, 255, 255),     // (0,1)
            (255, 255, 0, 255),   // (1,1)
            (0, 255, 255, 255),   // (0,2)
            (255, 0, 255, 255),   // (1,2)
        ]
        var data = Data(capacity: pixels.count * 4)
        var packed: [UInt32] = []
        for (r, g, b, a) in pixels {
            data.append(contentsOf: [r, g, b, a])
            packed.append(UInt32(r) | (UInt32(g) << 8) | (UInt32(b) << 16) | (UInt32(a) << 24))
        }
        return (Frame(data: data, width: 2, height: 3, seq: 1, rotation: rotation), packed)
    }

    private func rgbaPixels(of image: CGImage) -> [UInt32] {
        let width = image.width
        let height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: FrameImage.sRGB,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var result: [UInt32] = []
        result.reserveCapacity(width * height)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            result.append(
                UInt32(bytes[i])
                    | (UInt32(bytes[i + 1]) << 8)
                    | (UInt32(bytes[i + 2]) << 16)
                    | (UInt32(255) << 24)
            )
        }
        return result
    }

    func testUprightCGImageMatchesTextureRotationAcrossAllFourQuarterTurns() throws {
        for rotation in 0...3 {
            let (frame, srcPacked) = makeTestFrame(rotation: rotation)
            let image = try XCTUnwrap(FrameImage.uprightCGImage(from: frame), "rotation \(rotation)")
            let expectedSize = TextureRotation.uprightSize(posedWidth: 2, posedHeight: 3, rotation: rotation)
            XCTAssertEqual(image.width, expectedSize.width, "width for rotation \(rotation)")
            XCTAssertEqual(image.height, expectedSize.height, "height for rotation \(rotation)")

            let actual = rgbaPixels(of: image)
            for y in 0..<image.height {
                for x in 0..<image.width {
                    let src = TextureRotation.posedPoint(x: x, y: y, posedWidth: 2, posedHeight: 3, rotation: rotation)
                    let expectedPixel = srcPacked[src.y * 2 + src.x]
                    let actualPixel = actual[y * image.width + x]
                    XCTAssertEqual(
                        actualPixel,
                        expectedPixel,
                        "pixel mismatch at (\(x),\(y)) for rotation \(rotation)"
                    )
                }
            }
        }
    }

    func testFrameImageEncodeDownscalesAndSupportsPNGAndJPEG() throws {
        let width = 800
        let height = 400
        let data = Data(repeating: 0x80, count: width * height * 4)
        let frame = Frame(data: data, width: width, height: height, seq: 1)
        let image = try XCTUnwrap(FrameImage.cgImage(from: frame))

        let scaledPNG = try XCTUnwrap(FrameImage.encode(image, format: .png, maxDimension: 400))
        XCTAssertEqual(scaledPNG.width, 400)
        XCTAssertEqual(scaledPNG.height, 200)
        // PNG magic bytes: 89 50 4E 47
        XCTAssertEqual(Array(scaledPNG.data.prefix(4)), [0x89, 0x50, 0x4E, 0x47])

        let scaledJPEG = try XCTUnwrap(FrameImage.encode(image, format: .jpeg, maxDimension: 300, jpegQuality: 0.8))
        XCTAssertEqual(scaledJPEG.width, 300)
        XCTAssertEqual(scaledJPEG.height, 150)
        // JPEG magic bytes: FF D8
        XCTAssertEqual(Array(scaledJPEG.data.prefix(2)), [0xFF, 0xD8])
    }

    // MARK: - AdbClient lossy UTF-8 logcat & crash buffer dump

    private func makeFakeScript(_ body: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dhp-kit-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("tool")
        try ("#!/bin/sh\n" + body + "\n").write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script
    }

    func testAdbLogcatDumpPreservesEntriesWhenInvalidUTF8IsPresent() async throws {
        let fakeAdb = try makeFakeScript(#"""
        printf '09-10 15:34:12.345  100  101 I Demo: valid line\n'
        printf '09-10 15:34:12.400  100  101 E Demo: bad \377\376 bytes\n'
        """#)
        let client = AdbClient(adbURL: fakeAdb)
        let output = try await client.logcatDump(serial: "emulator-5554", lines: 50)
        XCTAssertTrue(output.contains("valid line"))
        XCTAssertTrue(output.contains("E Demo:"))
    }

    func testAdbLogcatCrashDumpPassesCrashBufferArgv() async throws {
        let argsFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("dhp-crash-args-\(UUID().uuidString).txt")
        addTeardownBlock { try? FileManager.default.removeItem(at: argsFile) }
        let fakeAdb = try makeFakeScript("""
        printf '%s\\n' "$@" > "\(argsFile.path)"
        printf '09-10 15:34:12.345  200  201 E AndroidRuntime: FATAL EXCEPTION: main\\n'
        """)
        let client = AdbClient(adbURL: fakeAdb)
        let dump = try await client.logcatCrashDump(serial: "emulator-5554", lines: 150)
        XCTAssertTrue(dump.contains("FATAL EXCEPTION"))
        let argv = try String(contentsOf: argsFile, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(argv, ["-s", "emulator-5554", "logcat", "-b", "crash", "-d", "-v", "threadtime", "-t", "150"])
    }

    // MARK: - SimctlClient.logShow

    func testSimctlLogShowStreamsIntoBoundedRingAndAllowsPredicateFreeText() async throws {
        let argsFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("dhp-simctl-logshow-\(UUID().uuidString).txt")
        addTeardownBlock { try? FileManager.default.removeItem(at: argsFile) }
        let fakeSimctl = try makeFakeScript("""
        printf '%s\\n' "$@" > "\(argsFile.path)"
        printf '{"timestamp":"2026-10-01 12:00:01.000000+0300","processID":10,"threadID":1,"processImagePath":"/App/All","subsystem":"sub","category":"cat","messageType":"Info","eventType":"logEvent","eventMessage":"m1"}\\n'
        printf '{"timestamp":"2026-10-01 12:00:02.000000+0300","processID":10,"threadID":1,"processImagePath":"/App/All","subsystem":"sub","category":"cat","messageType":"Error","eventType":"logEvent","eventMessage":"m2"}\\n'
        printf '{"timestamp":"2026-10-01 12:00:03.000000+0300","processID":10,"threadID":1,"processImagePath":"/App/All","subsystem":"sub","category":"cat","messageType":"Fault","eventType":"logEvent","eventMessage":"m3"}\\n'
        """)
        let udid = "11111111-2222-3333-4444-555555555555"
        let client = SimctlClient(simctlURL: fakeSimctl)

        // Predicate contains the word "all" inside freeText — must not be refused.
        let predicate = SimulatorLogStream.processPredicate("all")
        let result = try await client.logShow(
            udid: udid,
            lastSeconds: 20,
            includeInfo: true,
            includeDebug: false,
            predicate: predicate,
            limit: 2
        )

        XCTAssertTrue(result.truncated)
        XCTAssertEqual(result.entries.map(\.message), ["m2", "m3"])

        let argv = try String(contentsOf: argsFile, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(argv, [
            "spawn", udid, "log", "show",
            "--last", "20s",
            "--style", "ndjson",
            "--info",
            "--predicate", predicate,
        ])
    }
}
