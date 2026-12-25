import XCTest
@testable import Whistle
@testable import WhistleCore

@MainActor
final class DestinationPickerTests: XCTestCase {
    private let project = Project(id: "proj-1", name: "Project One", gitRemote: "git@example.com:one.git")

    func testMenuModelPutsConductorsBeforeProjects() {
        let model = DestinationPicker.menuModel(conductors: [ConductorFixtures.target], projects: [project])

        XCTAssertEqual(model, [
            .init(title: "Conductors", items: [.destination(.conductor(sessionId: "sess-1"), title: "Whistle Conductor")]),
            .init(title: "Projects", items: [.destination(.project(id: "proj-1"), title: "Project One")]),
        ])
    }

    func testMenuModelOmitsConductorSectionWhenNoneSaved() {
        let model = DestinationPicker.menuModel(conductors: [], projects: [project])

        XCTAssertFalse(model.contains { $0.title == "Conductors" })
        XCTAssertNil(model.first?.title)
    }

    func testMenuModelOffersConnectItemWhenNoConductors() {
        let model = DestinationPicker.menuModel(conductors: [], projects: [])

        XCTAssertEqual(model, [.init(title: nil, items: [.connectConductor])])
    }
}
