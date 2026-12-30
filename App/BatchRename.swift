import SwiftUI

enum BatchRenameCase: String, CaseIterable, Identifiable {
    case keep = "Keep"
    case lower = "lowercase"
    case upper = "UPPERCASE"
    case title = "Title Case"

    var id: String { rawValue }
}

enum BatchNumberPlacement: String, CaseIterable, Identifiable {
    case suffix = "Suffix"
    case prefix = "Prefix"
    case replaceStem = "Replace name"

    var id: String { rawValue }
}

struct BatchRenameItem: Identifiable, Equatable {
    let entry: Entry
    let targetName: String
    let conflict: String?

    var id: String { entry.id }
    var changed: Bool { targetName != entry.name }

    static func == (lhs: BatchRenameItem, rhs: BatchRenameItem) -> Bool {
        lhs.entry.id == rhs.entry.id && lhs.targetName == rhs.targetName && lhs.conflict == rhs.conflict
    }
}

struct BatchRenamePlan {
    var find = ""
    var replace = ""
    var caseSensitive = false
    var includeExtension = false
    var prefix = ""
    var suffix = ""
    var letterCase: BatchRenameCase = .keep
    var numbering = false
    var startNumber = 1
    var padDigits = 3
    var numberSeparator = "_"
    var numberPlacement: BatchNumberPlacement = .suffix
    var baseName = ""

    func transform(entry: Entry, index: Int) -> String {
        let original = entry.name
        let ext: String
        var stem: String
        if entry.isFolder || includeExtension {
            stem = original
            ext = ""
        } else {
            let ns = original as NSString
            let rawExt = ns.pathExtension
            if rawExt.isEmpty || original.hasPrefix(".") && ns.deletingPathExtension.isEmpty {
                stem = original
                ext = ""
            } else {
                stem = ns.deletingPathExtension
                ext = "." + rawExt
            }
        }

        if !find.isEmpty {
            let options: String.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
            stem = stem.replacingOccurrences(of: find, with: replace, options: options)
        }

        switch letterCase {
        case .keep: break
        case .lower: stem = stem.lowercased()
        case .upper: stem = stem.uppercased()
        case .title: stem = stem.localizedCapitalized
        }

        if numbering {
            let number = startNumber + index
            let formatted = String(format: "%0*d", max(1, min(padDigits, 6)), number)
            switch numberPlacement {
            case .suffix:
                stem = stem + numberSeparator + formatted
            case .prefix:
                stem = formatted + numberSeparator + stem
            case .replaceStem:
                let base = baseName.isEmpty ? "" : baseName + numberSeparator
                stem = base + formatted
            }
        }

        stem = prefix + stem + suffix
        return (stem + ext).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func preview(for entries: [Entry], allSiblings: [String], windowsSafe: Bool = false) -> (items: [BatchRenameItem], hasConflicts: Bool) {
        let selectedKeys = Set(entries.map { $0.name.lowercased() })
        let untouchedSiblings = Set(allSiblings.map { $0.lowercased() }.filter { !selectedKeys.contains($0) })

        var proposed: [(Entry, String)] = []
        var counts: [String: Int] = [:]
        for (idx, entry) in entries.enumerated() {
            let target = transform(entry: entry, index: idx)
            proposed.append((entry, target))
            counts[target.lowercased(), default: 0] += 1
        }

        var hasConflicts = false
        let items = proposed.map { (entry, target) -> BatchRenameItem in
            var conflict: String?
            if target.isEmpty {
                conflict = "Name cannot be empty."
            } else if (try? safeName(target)) == nil {
                conflict = "Invalid filename characters."
            } else if target != entry.name, (try? HiddenNames.refuse(target)) == nil {
                conflict = ReplaceWords.hiddenName
            } else if windowsSafe && (try? Transfer.windowsName(target)) == nil {
                conflict = "Windows does not allow this name."
            } else if (counts[target.lowercased()] ?? 0) > 1 {
                conflict = "Duplicate target name."
            } else if target.lowercased() != entry.name.lowercased() && untouchedSiblings.contains(target.lowercased()) {
                conflict = "Already exists in folder."
            }
            if conflict != nil { hasConflicts = true }
            return BatchRenameItem(entry: entry, targetName: target, conflict: conflict)
        }
        return (items, hasConflicts)
    }
}

enum BatchRenameExecutor {
    // Two-phase collision-free rename so cycles (a -> b, b -> a) and shifts (1 -> 2, 2 -> 3) succeed safely.
    // Build 74: where the folder's hidden items can be listed, every step is recorded before the first
    // rename, so a relaunch puts each item back under its original name.
    static func execute(_ pairs: [(entry: Entry, target: String)], at location: Location,
                        recovery: OperationRecovery = .shared) async throws -> Int {
        let changes = pairs.filter { $0.entry.name != $0.target }
        guard !changes.isEmpty else { return 0 }
        for item in changes { try HiddenNames.refuse(item.target) }

        let folder = await OperationRecovery.directory(for: location)
        var record: OperationRecord?
        if let folder {
            // Earlier interrupted changes in this folder are settled first.
            try await recovery.recover(in: folder.scope, directory: folder.directory)
            let listed = try await folder.directory.items(naming: Set(changes.map { $0.entry.name }))
            let steps = changes.map { item in
                OperationRecord.RenameStep(original: item.entry.name, hidden: ".NX-rename-\(UUID().uuidString)",
                                           target: item.target,
                                           identity: listed.first { $0.name == item.entry.name }?.identity)
            }
            let started = OperationRecord.rename(in: folder.scope, steps: steps, launch: recovery.launch)
            // Without room for the record nothing is renamed.
            try recovery.begin(started)
            record = started
        }

        var published = 0
        var staged: [(original: Entry, tempName: String, target: String)] = []
        do {
            for (index, item) in changes.enumerated() {
                let tempName = record?.steps[index].hidden ?? ".NX-rename-\(UUID().uuidString)"
                try recovery.pass("rename.before-hide.\(index)")
                try await FileActions.perform(.rename(item.entry, tempName), at: location, isTyped: false)
                staged.append((original: item.entry, tempName: tempName, target: item.target))
                try recovery.pass("rename.after-hide.\(index)")
            }
            for (index, item) in staged.enumerated() {
                let tempEntry = Entry(id: item.tempName, name: item.tempName, isFolder: item.original.isFolder,
                                      bytes: item.original.bytes, date: item.original.date,
                                      placeRole: item.original.placeRole)
                try recovery.pass("rename.before-publish.\(index)")
                try await FileActions.perform(.rename(tempEntry, item.target), at: location)
                published += 1
                try recovery.pass("rename.after-publish.\(index)")
            }
            if var finished = record {
                recovery.commit(&finished)
                recovery.finish(finished.id)
            }
            return changes.count
        } catch {
            if error is OperationRecovery.Interrupted {
                if let record { recovery.release(record.id) }
                throw error
            }
            // Vacate all final names before restoring the originals, including cycles.
            var incomplete = false
            for item in staged.prefix(published).reversed() {
                let final = Entry(id: item.target, name: item.target, isFolder: item.original.isFolder,
                                  bytes: item.original.bytes, date: item.original.date, placeRole: item.original.placeRole)
                do { try await FileActions.perform(.rename(final, item.tempName), at: location, isTyped: false) }
                catch { incomplete = true }
            }
            for item in staged.reversed() {
                let tempEntry = Entry(id: item.tempName, name: item.tempName, isFolder: item.original.isFolder,
                                      bytes: item.original.bytes, date: item.original.date,
                                      placeRole: item.original.placeRole)
                do { try await FileActions.perform(.rename(tempEntry, item.original.name), at: location, isTyped: false) }
                catch { incomplete = true }
            }
            if let record, let folder {
                // The record settles whatever the rollback left; if the folder can't be reached it stays for later.
                incomplete = !(await recovery.settle(record, directory: folder.directory))
            }
            if incomplete {
                NXDiagnostics.shared.event("rename_recovery_needed", item: published)
                if record != nil {
                    throw ExplorerError("Rename stopped. Some items need recovery. Reopen this folder to put them back.")
                }
                throw ExplorerError("Rename stopped. Some items need recovery. Keep all .NX-rename- files.")
            }
            throw error
        }
    }
}

struct BatchRenameRequest: Identifiable {
    let id = UUID()
    let entries: [Entry]
    let allSiblings: [String]
    let location: Location
}

struct BatchRenameSheet: View {
    let request: BatchRenameRequest
    let onApply: ([(entry: Entry, target: String)]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var plan = BatchRenamePlan()

    private var isWindowsShare: Bool {
        if case .share = request.location { return true }
        return false
    }

    var body: some View {
        let result = plan.preview(for: request.entries, allSiblings: request.allSiblings, windowsSafe: isWindowsShare)
        let changedCount = result.items.filter(\.changed).count

        NavigationStack {
            Form {
                Section("Find & Replace") {
                    TextField("Find text", text: $plan.find)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("batch-rename-find")
                    TextField("Replace with", text: $plan.replace)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("batch-rename-replace")
                    Toggle("Case sensitive", isOn: $plan.caseSensitive)
                    Toggle("Include file extension", isOn: $plan.includeExtension)
                }

                Section("Prefix, Suffix & Case") {
                    TextField("Prefix", text: $plan.prefix)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Suffix (before extension)", text: $plan.suffix)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("Letter case", selection: $plan.letterCase) {
                        ForEach(BatchRenameCase.allCases) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                }

                Section("Sequential numbering") {
                    Toggle("Add sequence number", isOn: $plan.numbering)
                    if plan.numbering {
                        Picker("Placement", selection: $plan.numberPlacement) {
                            ForEach(BatchNumberPlacement.allCases) { option in
                                Text(option.rawValue).tag(option)
                            }
                        }
                        if plan.numberPlacement == .replaceStem {
                            TextField("Base name (e.g. Part)", text: $plan.baseName)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        Stepper("Start at: \(plan.startNumber)", value: $plan.startNumber, in: 0...99999)
                        Picker("Digits", selection: $plan.padDigits) {
                            Text("1 (1, 2)").tag(1)
                            Text("2 (01, 02)").tag(2)
                            Text("3 (001, 002)").tag(3)
                            Text("4 (0001, 0002)").tag(4)
                        }
                        Picker("Separator", selection: $plan.numberSeparator) {
                            Text("Underscore (_)").tag("_")
                            Text("Hyphen (-)").tag("-")
                            Text("Space").tag(" ")
                            Text("None").tag("")
                        }
                    }
                }

                Section("Preview (\(changedCount) of \(result.items.count) changed)") {
                    ForEach(result.items) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.entry.name)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .strikethrough(item.changed && item.conflict == nil)
                            HStack(spacing: 4) {
                                Image(systemName: item.conflict != nil ? "exclamationmark.triangle.fill" : (item.changed ? "arrow.right" : "equal"))
                                    .font(.caption2)
                                    .foregroundStyle(item.conflict != nil ? Seaglass.red : (item.changed ? Seaglass.teal : .secondary))
                                Text(item.targetName.isEmpty ? "(empty)" : item.targetName)
                                    .font(.callout.weight(item.changed ? .medium : .regular))
                                    .foregroundStyle(item.conflict != nil ? Seaglass.red : .primary)
                            }
                            if let conflict = item.conflict {
                                Text(conflict).font(.caption2).foregroundStyle(Seaglass.red)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle("Batch rename (\(request.entries.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Rename") {
                        let pairs = result.items.filter(\.changed).map { (entry: $0.entry, target: $0.targetName) }
                        dismiss()
                        onApply(pairs)
                    }
                    .disabled(result.hasConflicts || changedCount == 0)
                    .accessibilityIdentifier("batch-rename-apply")
                }
            }
        }
    }
}
