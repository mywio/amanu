import AppKit

@MainActor
final class MeetingParticipantsView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let input = NSTextField()
    private let add = NSButton()
    private let remove = NSButton()
    private let table = NSTableView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private var directory: URL?
    private var lastDirectory: URL?
    private var names: [String] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        let hint = localised("Participant name", "Имя участника")
        input.placeholderString = hint
        input.setAccessibilityLabel(hint)
        input.identifier = .init("participant-name")
        input.target = self
        input.action = #selector(addName)
        // Return adds the name. Moving focus to another control does not submit it.
        (input.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
        for (button, title, action) in [
            (add, localised("Add", "Добавить"), #selector(addName)),
            (remove, localised("Remove", "Удалить"), #selector(removeName)),
        ] {
            button.title = title
            button.bezelStyle = .rounded
            button.target = self
            button.action = action
        }
        add.identifier = .init("add-participant")
        remove.identifier = .init("remove-participant")
        let controls = NSStackView(views: [input, add, remove])

        table.headerView = nil
        table.identifier = .init("meeting-participants")
        table.usesAlternatingRowBackgroundColors = true
        table.setAccessibilityLabel(localised("Meeting participants", "Участники встречи"))
        let column = NSTableColumn(identifier: .init("participant"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = table

        let stack = NSStackView(views: [controls, status, scroll])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            controls.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ directory: URL?) {
        self.directory = directory
        if let directory, directory != lastDirectory {
            input.stringValue = ""
            lastDirectory = directory
        }
        do {
            display(try directory.map { try MeetingParticipants.read(from: $0) } ?? [])
            status.isHidden = true
            input.isEnabled = directory != nil
            add.isEnabled = directory != nil
        } catch {
            display([])
            input.isEnabled = false
            add.isEnabled = false
            showError(error)
        }
    }

    private func display(_ names: [String]) {
        self.names = names
        table.deselectAll(nil)
        table.reloadData()
        remove.isEnabled = false
    }

    private func showError(_ error: Error) {
        status.stringValue = localised("Couldn’t update participants", "Не удалось обновить список участников")
            + " — " + error.localizedDescription
        status.isHidden = false
    }

    private func apply(_ edit: MeetingParticipants.Edit) -> Bool {
        guard let directory else { return false }
        do {
            display(try MeetingParticipants.apply(edit, in: directory))
            status.isHidden = true
            return true
        } catch {
            showError(error)
            return false
        }
    }

    @objc private func addName() {
        if apply(.add(input.stringValue)) {
            input.stringValue = ""
            window?.makeFirstResponder(input)
        }
    }

    @objc private func removeName() {
        guard names.indices.contains(table.selectedRow) else { return }
        _ = apply(.remove(names[table.selectedRow]))
    }

    func numberOfRows(in tableView: NSTableView) -> Int { names.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let label = NSTextField(labelWithString: names[row])
        label.identifier = .init("meeting-participants")
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        remove.isEnabled = names.indices.contains(table.selectedRow)
    }
}
