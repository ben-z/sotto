import Foundation
import Testing
@testable import SottoCore

@Suite struct GroqClientTests {
    @Test func multipartUsesTheImportedAudioFormatAndKeepsTheOriginalNamePrivate() throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try! FileManager.default.removeItem(at: directory) }
        let body = directory.appendingPathComponent("body")
        for (ext, type) in [
            ("M4A", "audio/mp4"), ("mp4", "audio/mp4"), ("mp3", "audio/mpeg"),
            ("wav", "audio/wav"), ("FLAC", "audio/flac"), ("ogg", "audio/ogg"), ("webm", "audio/webm")
        ] {
            let audio = directory.appendingPathComponent("private name.\(ext)")
            try Data([1, 2, 3]).write(to: audio)
            try GroqClient.writeMultipart(audio: audio, destination: body, boundary: "TEST", fields: [])
            let content = try String(contentsOf: body, encoding: .utf8)
            #expect(content.contains("filename=\"recording.\(ext.lowercased())\"\r\nContent-Type: \(type)\r\n"))
            #expect(!content.contains("private name"))
        }
    }

    @Test func multipartRejectsUnknownExtensionsBeforeWritingHeaders() throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try! FileManager.default.removeItem(at: directory) }
        let audio = directory.appendingPathComponent("private.wav\"\r\nX-Header: test")
        let body = directory.appendingPathComponent("body")
        try Data([1, 2, 3]).write(to: audio)
        #expect(throws: SottoError.self) {
            try GroqClient.writeMultipart(audio: audio, destination: body, boundary: "TEST", fields: [])
        }
        #expect(!FileManager.default.fileExists(atPath: body.path))
    }
}
