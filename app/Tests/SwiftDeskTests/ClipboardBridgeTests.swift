import AppKit
import SwiftDeskCore
import SwiftDeskHostCore
import XCTest
@testable import SwiftDesk

@MainActor
final class ClipboardBridgeTests: XCTestCase {
    func testExplicitDropToInactiveViewerSendsOnlyDraggedFileAndPastesThere() async throws {
        let delivered = expectation(description: "Drop arrived at target host")
        let pasted = expectation(description: "Target host received paste command")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".txt")
        let contents = Data("Dragged file".utf8)
        try contents.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let host = SwiftDeskHost(configuration: .init(
            files: FileTransferHandlers(allowed: { true }, receive: { urls in
                guard urls.count == 1, let received = urls.first else { return false }
                defer { try? FileManager.default.removeItem(at: received.deletingLastPathComponent()) }
                XCTAssertEqual(try? Data(contentsOf: received), contents)
                delivered.fulfill()
                return true
            }),
            identity: DeviceIdentity(), hostName: "Drop target", port: 0,
            frameSource: SyntheticFrameSource(width: 480, height: 320),
            onInputEvent: { event in
                if case .keyDown(9, .command, _) = event { pasted.fulfill() }
            }
        ))
        let port = try await host.start()
        let core = CoreClient(profile: .syntheticFallback(channel: .appStore))
        core.connect()
        let board = makeUniquePasteboard()
        XCTAssertTrue(board.setString("private local text", forType: .string))
        let bridge = ClipboardBridge(pasteboard: board)
        defer {
            bridge.detach()
            core.closeRemoteSessions()
            Task { await host.stop(); await core.shutdownCore() }
        }
        let session = RemoteSession(core: core)
        let connected = expectation(description: "Connected to drop target")
        session.onConnected = { connected.fulfill() }
        session.startSession(peer: "127.0.0.1:\(port)", password: "", forceRelay: false, audioEnabled: false,
                             clipboardMode: .bidirectional, fileCopyPaste: true)
        await fulfillment(of: [connected], timeout: 5)
        bridge.attach(to: session)
        let other = RemoteSession(core: core)
        other.simulatePreviewSessionConnected(session: UUID())
        other.setClipboardFocused(true)
        let handlers = session.fileHandlers(for: try XCTUnwrap(session.sessionID))
        XCTAssertTrue(bridge.dropFiles([file]))
        XCTAssertTrue(handlers.uploadAllowed())
        XCTAssertFalse(handlers.allowed())
        await fulfillment(of: [delivered, pasted], timeout: 5)
        XCTAssertTrue(other.hasClipboardFocus)
        XCTAssertFalse(session.hasClipboardFocus)
        XCTAssertFalse(handlers.uploadAllowed())
        XCTAssertEqual(board.string(forType: .string), "private local text")
    }

    func testInactiveDropCannotReadOrPublishSharedClipboard() {
        let board = makeUniquePasteboard()
        board.clearContents()
        XCTAssertTrue(board.setString("local clipboard", forType: .string))
        let changeCount = board.changeCount
        let core = CoreClient(profile: .syntheticFallback(channel: .appStore))
        let session = RemoteSession(core: core)
        let sessionID = UUID()
        session.simulatePreviewSessionConnected(session: sessionID)
        session.setSessionClipboard(mode: .bidirectional, fileSync: true)
        let bridge = ClipboardBridge(pasteboard: board)
        bridge.attach(to: session)
        defer {
            bridge.detach()
            core.closeRemoteSessions()
        }

        let handlers = session.fileHandlers(for: sessionID)
        let file = URL(fileURLWithPath: "/tmp/dropped.txt")
        XCTAssertFalse(handlers.allowed())
        XCTAssertFalse(handlers.receive([file]))
        XCTAssertFalse(session.pushClipboardFiles([file.path], paste: true))
        // A preview session has no transport, so even a valid drop cannot upload.
        XCTAssertFalse(bridge.dropFiles([file]))
        XCTAssertFalse(bridge.dropFiles([URL(string: "https://example.com/file")!]))
        XCTAssertFalse(session.hasClipboardFocus)
        XCTAssertEqual(board.changeCount, changeCount)
        XCTAssertEqual(board.string(forType: .string), "local clipboard")

        bridge.setWindowFocused(true)
        XCTAssertTrue(handlers.allowed())
        XCTAssertFalse(session.fileHandlers(for: UUID()).allowed())
        bridge.setWindowFocused(false)
        XCTAssertFalse(handlers.receive([file]))
        XCTAssertEqual(board.changeCount, changeCount)
    }

    func testOnlyFocusedSessionCanSendAndReceiveSharedPasteboardContents() {
        let board = makeUniquePasteboard()
        let core = CoreClient(profile: .syntheticFallback(channel: .appStore))
        let first = RemoteSession(core: core)
        let second = RemoteSession(core: core)
        first.simulatePreviewSessionConnected(session: UUID())
        second.simulatePreviewSessionConnected(session: UUID())
        first.setSessionClipboard(mode: .bidirectional, fileSync: true)
        second.setSessionClipboard(mode: .bidirectional, fileSync: true)
        let firstBridge = ClipboardBridge(pasteboard: board)
        let secondBridge = ClipboardBridge(pasteboard: board)
        firstBridge.attach(to: first)
        secondBridge.attach(to: second)
        defer {
            firstBridge.detach()
            secondBridge.detach()
            core.closeRemoteSessions()
        }

        firstBridge.setWindowFocused(true)
        first.onRemoteClipboard?([ClipboardWireItem(format: "text", text: "first peer")])
        second.onRemoteClipboard?([ClipboardWireItem(format: "text", text: "second peer")])
        XCTAssertEqual(board.string(forType: .string), "first peer")
        XCTAssertFalse(second.writeRemoteClipboardFiles?([URL(fileURLWithPath: "/tmp/other.txt")]) ?? true)

        // A new key window can arrive before the old window's resign event.
        secondBridge.setWindowFocused(true)
        first.onRemoteClipboard?([ClipboardWireItem(format: "text", text: "stale update")])
        XCTAssertEqual(board.string(forType: .string), "first peer")
        XCTAssertFalse(first.writeRemoteClipboardFiles?([URL(fileURLWithPath: "/tmp/stale.txt")]) ?? true)
        firstBridge.setWindowFocused(false)
        let file = URL(fileURLWithPath: "/tmp/new.txt")
        XCTAssertTrue(second.writeRemoteClipboardFiles?([file]) ?? false)
        XCTAssertEqual(ClipboardPolicy.inspect(pasteboard: board), .remoteOwned)

        let sensitive = NSPasteboardItem()
        sensitive.setString("protected", forType: .string)
        sensitive.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([sensitive]))
        firstBridge.sendLocalClipboardNow(allowSensitive: false)
        secondBridge.sendLocalClipboardNow(allowSensitive: false)
        XCTAssertNil(firstBridge.notice)
        XCTAssertEqual(secondBridge.notice, .sensitiveBlocked(changeCount: board.changeCount))
    }

    func testReceivedFileURLsAreReadableAndNeverEchoed() {
        let board = makeUniquePasteboard()
        let files = [URL(fileURLWithPath: "/tmp/测试 1.png"), URL(fileURLWithPath: "/tmp/2.txt")]
        XCTAssertTrue(ClipboardPolicy.writeFiles(files, to: board))
        XCTAssertEqual(ClipboardPolicy.inspect(pasteboard: board), .remoteOwned)
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(urls, files)
    }

    private func makeUniquePasteboard() -> NSPasteboard {
        let pb = NSPasteboard.withUniqueName()
        addTeardownBlock { pb.releaseGlobally() }
        return pb
    }

    func testSensitivePasteboardTypesAreDetected() {
        XCTAssertTrue(ClipboardPolicy.isSensitive(typeNames: ["public.utf8-plain-text", "org.nspasteboard.ConcealedType"]))
        XCTAssertTrue(ClipboardPolicy.isSensitive(typeNames: ["org.nspasteboard.TransientType"]))
        XCTAssertTrue(ClipboardPolicy.isSensitive(typeNames: ["org.nspasteboard.AutoGeneratedType"]))
        XCTAssertTrue(ClipboardPolicy.isSensitive(typeNames: ["com.agilebits.onepassword"]))
        XCTAssertFalse(ClipboardPolicy.isSensitive(typeNames: ["public.utf8-plain-text", "public.html"]))
    }

    func testInspectSkipsSensitivePasteboardUnlessExplicitlyAllowed() {
        let pb = makeUniquePasteboard()
        let item = NSPasteboardItem()
        item.setString("s3cr3t-pass", forType: .string)
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pb.clearContents()
        XCTAssertTrue(pb.writeObjects([item]))

        XCTAssertEqual(ClipboardPolicy.inspect(pasteboard: pb, allowSensitive: false), .sensitive)
        XCTAssertEqual(
            ClipboardPolicy.inspect(pasteboard: pb, allowSensitive: true),
            .items([ClipboardWireItem(format: "text", text: "s3cr3t-pass")])
        )
    }

    func testWriteTagsClientOwnerAndPreventsEchoLoop() {
        let pb = makeUniquePasteboard()
        let items = [
            ClipboardWireItem(format: "text", text: "hello remote"),
            ClipboardWireItem(format: "html", text: "<b>hello remote</b>"),
        ]

        XCTAssertTrue(ClipboardPolicy.write(items: items, to: pb))
        XCTAssertEqual(pb.string(forType: .string), "hello remote")
        XCTAssertEqual(pb.string(forType: .html), "<b>hello remote</b>")
        XCTAssertEqual(ClipboardPolicy.inspect(pasteboard: pb, allowSensitive: false), .remoteOwned)
    }

    func testRemoteFileOwnerAndPlaceholderPathsAreNeverEchoed() {
        let pb = makeUniquePasteboard()
        let item = NSPasteboardItem()
        item.setString("", forType: ClipboardPolicy.remoteFileOwnerType)
        pb.clearContents()
        XCTAssertTrue(pb.writeObjects([item]))
        XCTAssertEqual(ClipboardPolicy.inspect(pasteboard: pb), .remoteOwned)

        let uuid = UUID().uuidString.lowercased()
        XCTAssertTrue(ClipboardPolicy.isRemoteFilePlaceholderPath("/tmp/.swiftdesk_\(uuid)"))
        XCTAssertTrue(ClipboardPolicy.isRemoteFilePlaceholderPath("/private/tmp/.swiftdesk_\(uuid)"))
        XCTAssertFalse(ClipboardPolicy.isRemoteFilePlaceholderPath("/Users/demo/Desktop/report.pdf"))
    }

    func testInspectDetectsLocalFilesAndTranscodesTiffToPng() throws {
        let pb = makeUniquePasteboard()
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("swiftdesk-clip-test-\(UUID().uuidString).txt")
        try "sample".write(to: tempURL, atomically: true, encoding: .utf8)
        addTeardownBlock { try? FileManager.default.removeItem(at: tempURL) }

        pb.clearContents()
        XCTAssertTrue(pb.writeObjects([tempURL as NSURL]))
        if case .files(let paths) = ClipboardPolicy.inspect(pasteboard: pb, includeFiles: true) {
            XCTAssertEqual(paths.map { URL(fileURLWithPath: $0).standardizedFileURL.path },
                           [tempURL.standardizedFileURL.path])
        } else {
            XCTFail("Expected local file URLs to be detected")
        }

        // Verify TIFF image gets transcoded into PNG wire format.
        let image = NSImage(size: NSSize(width: 2, height: 2))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 2, height: 2)).fill()
        image.unlockFocus()
        let tiff = try XCTUnwrap(image.tiffRepresentation)
        pb.clearContents()
        pb.setData(tiff, forType: .tiff)

        if case .items(let items) = ClipboardPolicy.inspect(pasteboard: pb) {
            XCTAssertEqual(items.count, 1)
            XCTAssertEqual(items[0].format, "image_png")
            let png = try XCTUnwrap(items[0].base64.flatMap { Data(base64Encoded: $0) })
            XCTAssertTrue(png.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
        } else {
            XCTFail("Expected TIFF pasteboard image to transcode to PNG")
        }
    }

    func testPasteShortcutsAndKeystrokeChunking() {
        XCTAssertTrue(ClipboardPolicy.isPasteShortcut(keyCode: 9, modifiers: [.command]))
        XCTAssertTrue(ClipboardPolicy.isPasteShortcut(keyCode: 9, modifiers: [.command, .option, .shift]))
        XCTAssertFalse(ClipboardPolicy.isPasteShortcut(keyCode: 9, modifiers: [.command, .control, .shift]))
        XCTAssertFalse(ClipboardPolicy.isPasteShortcut(keyCode: 8, modifiers: [.command])) // Cmd+C

        XCTAssertTrue(ClipboardPolicy.isPasteAsKeystrokesShortcut(keyCode: 9, modifiers: [.command, .control, .shift]))
        XCTAssertFalse(ClipboardPolicy.isPasteAsKeystrokesShortcut(keyCode: 9, modifiers: [.command]))

        let longText = String(repeating: "a", count: ClipboardPolicy.maxKeystrokeCharacters + 500)
        let chunks = ClipboardPolicy.keystrokeChunks(for: longText, chunkSize: 100)
        XCTAssertEqual(chunks.reduce(0) { $0 + $1.count }, ClipboardPolicy.maxKeystrokeCharacters)
        XCTAssertEqual(chunks.first?.count, 100)
    }

    func testClipboardFileProgressParsing() {
        let progress = ClipboardFileProgress.parse([
            "active": true,
            "percent": 0.42,
            "completed_bytes": 420,
            "total_bytes": 1000,
            "file_count": 3,
            "completed_files": 1,
            "current_file": "Deck.key",
            "is_finished": false,
            "is_canceled": false,
            "is_failed": false,
        ])
        XCTAssertTrue(progress.active)
        XCTAssertEqual(progress.percent, 0.42, accuracy: 0.001)
        XCTAssertEqual(progress.currentFile, "Deck.key")
        XCTAssertEqual(progress.fileCount, 3)
        XCTAssertFalse(progress.isFailed)
    }
}
