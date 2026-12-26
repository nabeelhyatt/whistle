// DestinationPicker.swift
// The rail's "TO: <NAME>" menu (capture-panel-redesign spec's departure-board
// look): saved Conductor chats first, then cloud planning projects.

import SwiftUI
import WhistleCore

struct DestinationPicker: View {
    let conductors: [ConductorTarget]
    let projects: [Project]
    let selection: CaptureDestination?
    var onSelect: (CaptureDestination) -> Void
    var onConnectConductor: () -> Void
    /// Set on the "Duplicate as new capture" pre-fill path so the menu can
    /// take first-responder focus.
    var isFocused: FocusState<Bool>.Binding

    enum Item: Equatable {
        case destination(CaptureDestination, title: String)
        case connectConductor
    }

    struct MenuSection: Equatable {
        var title: String?
        var items: [Item]
    }

    var body: some View {
        Menu {
            let sections = Self.menuModel(conductors: conductors, projects: projects)
            ForEach(Array(sections.enumerated()), id: \.offset) { _, section in
                if let title = section.title {
                    Section(title) { buttons(section.items) }
                } else {
                    if section.items == [.connectConductor], sections.count > 1 {
                        Divider()
                    }
                    buttons(section.items)
                }
            }
        } label: {
            Text("TO: \((selectedName ?? "—").uppercased())")
                .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                .tracking(2.3)
                .foregroundColor(PanelTheme.accentAmber)
                .lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        // Vertical-only: the label stays one line but accepts horizontal
        // compression, so a long name truncates instead of widening the rail.
        .fixedSize(horizontal: false, vertical: true)
        .focused(isFocused)
    }

    private func buttons(_ items: [Item]) -> some View {
        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
            switch item {
            case let .destination(destination, title):
                Button(title) { onSelect(destination) }
            case .connectConductor:
                Button("Connect a Conductor…", action: onConnectConductor)
            }
        }
    }

    private var selectedName: String? {
        switch selection {
        case let .conductor(sessionId):
            return conductors.first { $0.id == sessionId }?.name
        case let .project(id):
            return projects.first { $0.id == id }?.name
        case nil:
            return nil
        }
    }

    /// Pure so it's unit-testable without SwiftUI.
    static func menuModel(conductors: [ConductorTarget], projects: [Project]) -> [MenuSection] {
        var sections: [MenuSection] = []
        if !conductors.isEmpty {
            sections.append(MenuSection(
                title: "Conductors",
                items: conductors.map { .destination(.conductor(sessionId: $0.id), title: $0.name) }
            ))
        }
        func items(_ projects: [Project]) -> [Item] {
            projects.map { .destination(.project(id: $0.id), title: $0.name) }
        }
        if ProjectPicker.distinctOrgLabelCount(projects) > 1 {
            sections += ProjectPicker.groupedByOrg(projects).map {
                MenuSection(title: $0.orgLabel, items: items($0.projects))
            }
        } else if !projects.isEmpty {
            sections.append(MenuSection(title: conductors.isEmpty ? nil : "Projects", items: items(projects)))
        }
        if conductors.isEmpty {
            sections.append(MenuSection(title: nil, items: [.connectConductor]))
        }
        return sections
    }
}
