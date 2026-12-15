import XCTest
@testable import GhostyCore

/// El contrato de pasos con los MISMOS casos que web y Android. La fuente vive en gs
/// (`app/lib/narracion.cases.json`); la copia la pone `scripts/sync-narration-cases.sh` de allá.
final class AgentNarrationCasesTests: XCTestCase {
    private struct Cases: Decodable {
        struct Live: Decodable { let name: String; let parts: [String]; let tail: String; let steps: [String]; let rest: String }
        struct Saved: Decodable { let name: String; let text: String; let steps: [String]; let rest: String }
        let live: [Live]
        let saved: [Saved]
    }

    private func load() throws -> Cases {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("NarrationCases.json")
        return try JSONDecoder().decode(Cases.self, from: Data(contentsOf: url))
    }

    func testLiveCases() throws {
        for c in try load().live {
            var text = ""
            let cuts = c.parts.map { part -> Int in text += part; return text.count }
            let r = AgentNarration.split(text + c.tail, cuts: cuts)
            XCTAssertEqual(r.steps, c.steps, c.name)
            XCTAssertEqual(r.rest, c.rest, c.name)
        }
    }

    func testSavedCases() throws {
        for c in try load().saved {
            let r = AgentNarration.split(c.text)
            XCTAssertEqual(r.steps, c.steps, c.name)
            XCTAssertEqual(r.rest, c.rest, c.name)
        }
    }
}
