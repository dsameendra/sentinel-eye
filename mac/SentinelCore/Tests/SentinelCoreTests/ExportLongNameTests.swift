import Testing
@testable import SentinelCore

@Suite("Export file names, long ones")
struct ExportLongNameTests {
    @Test("cutting a long name short never leaves it hidden")
    func truncationDoesNotExposeADot() {
        let tail = String(repeating: "x", count: 199)
        let name = ExportSave.suggestedFileName(
            headers: ["Content-Disposition": "attachment; filename=\"export. \(tail).zip\""], jobID: "j", package: nil
        )
        #expect(!name.hasPrefix(".") && !name.hasPrefix(" "))
        #expect(name.count <= 200)
        #expect(name.hasSuffix(".zip"))
    }

    @Test("a name whose kept end starts with the dot")
    func dotExactlyAtTheCut() {
        let name = ExportSave.suggestedFileName(
            headers: ["Content-Disposition": "attachment; filename=\"a.\(String(repeating: "x", count: 199))\""],
            jobID: "j", package: nil
        )
        #expect(name == String(repeating: "x", count: 199))
    }
}
