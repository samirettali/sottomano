import Foundation
import Testing
@testable import Sottomano

@MainActor
struct ApplicationsTests {
    private let command = ["/usr/bin/open", "-a", "{}"]

    @Test func everyApplicationRunsFromThePathItIsListedAt() throws {
        let choices = Applications.choices()
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        #expect(choices.contains { $0.name == "Finder" })

        for choice in choices {
            let root = choice.subtitle.replacingOccurrences(of: "~", with: home)
            let path = root + "/" + choice.name + ".app"

            #expect(choice.value == choice.name)
            #expect(choice.filling(command) == ["/usr/bin/open", "-a", path])
        }
    }

    @Test func anyOtherRowRunsWithItsValue() {
        let choice = Choice(value: "https://example.com", name: "example")

        #expect(choice.filling(["/usr/bin/open", "{}"]) == ["/usr/bin/open", "https://example.com"])
    }
}
