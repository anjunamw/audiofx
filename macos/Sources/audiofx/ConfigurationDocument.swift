import Foundation

enum ConfigurationDocumentError: Error, LocalizedError, Sendable {
    case fileChangedOnDisk(URL)
    case invalidUTF8(URL)
    case renderedConfigMismatch

    var errorDescription: String? {
        switch self {
        case .fileChangedOnDisk(let url):
            return "The configuration changed on disk after it was opened: \(url.path)"
        case .invalidUTF8(let url):
            return "The configuration is not valid UTF-8: \(url.path)"
        case .renderedConfigMismatch:
            return "The rendered TOML did not round-trip to the edited configuration; nothing was written."
        }
    }
}

/// A config.toml document that retains its original text and rewrites only the
/// schema-owned assignments/blocks. Unknown sections, unknown keys, comments,
/// inline comments, blank lines, newline style, and commented-out examples are
/// left intact. Structural order/EQ edits necessarily canonicalize their active
/// assignment lines, but preserve surrounding commentary.
struct ConfigurationDocument: Sendable, Equatable {
    private(set) var url: URL
    private(set) var source: String
    private(set) var savedConfig: Config

    static func open(url: URL) throws -> ConfigurationDocument {
        let data = try Data(contentsOf: url)
        guard let source = String(data: data, encoding: .utf8) else {
            throw ConfigurationDocumentError.invalidUTF8(url)
        }
        let config = try TOMLParser.parse(source: source)
        return ConfigurationDocument(url: url, source: source, savedConfig: config)
    }

    static func open(path: String) throws -> ConfigurationDocument {
        try open(url: URL(fileURLWithPath: path))
    }

    /// Creates a canonical new document when the editor was initialized from an
    /// in-memory Config rather than an existing file.
    static func create(config: Config, at url: URL) throws -> ConfigurationDocument {
        var editor = LossPreservingTOMLEditor(source: "")
        editor.apply(config: config, baseline: config)
        let rendered = editor.renderedSource
        guard try TOMLParser.parse(source: rendered) == config else {
            throw ConfigurationDocumentError.renderedConfigMismatch
        }
        try rendered.write(to: url, atomically: true, encoding: .utf8)
        return ConfigurationDocument(url: url, source: rendered, savedConfig: config)
    }

    /// Explicit persistence boundary. Live editor mutations and pipeline applies
    /// never call this method. The compare-before-write prevents silently
    /// overwriting an external text-editor change.
    mutating func save(_ config: Config) throws {
        let currentData = try Data(contentsOf: url)
        guard let currentSource = String(data: currentData, encoding: .utf8) else {
            throw ConfigurationDocumentError.invalidUTF8(url)
        }
        guard currentSource == source else {
            throw ConfigurationDocumentError.fileChangedOnDisk(url)
        }

        let rendered = try renderAndValidate(config)
        try writePreservingPermissions(rendered, to: url)
        source = rendered
        savedConfig = config
    }

    /// Writes this document to a new location and makes that URL the subsequent
    /// Save target. Save As does not mutate the original file.
    mutating func saveAs(to newURL: URL, config: Config) throws {
        if newURL.standardizedFileURL == url.standardizedFileURL {
            try save(config)
            return
        }
        let rendered = try renderAndValidate(config)
        try writePreservingPermissions(rendered, to: newURL)
        url = newURL
        source = rendered
        savedConfig = config
    }

    private func renderAndValidate(_ config: Config) throws -> String {
        var editor = LossPreservingTOMLEditor(source: source)
        editor.apply(config: config, baseline: savedConfig)
        let rendered = editor.renderedSource
        let reparsed = try TOMLParser.parse(source: rendered)
        guard reparsed == config else {
            throw ConfigurationDocumentError.renderedConfigMismatch
        }
        return rendered
    }

    private func writePreservingPermissions(_ rendered: String, to destination: URL) throws {
        let manager = FileManager.default
        let permissions =
            (try? manager.attributesOfItem(atPath: destination.path)[.posixPermissions])
            ?? (try? manager.attributesOfItem(atPath: url.path)[.posixPermissions])
        try rendered.write(to: destination, atomically: true, encoding: .utf8)
        if let permissions {
            try? manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: destination.path)
        }
    }
}

private struct LossPreservingTOMLEditor {
    private enum Section: Equatable {
        case device
        case preamp
        case order
        case ui
        case effect(String)
        case eqBand
        case sidechain
        case other(String)
    }

    private struct Block {
        let section: Section
        let headerIndex: Int
        let endIndex: Int
    }

    private var lines: [String]
    private let newline: String
    private let hadFinalNewline: Bool

    init(source: String) {
        newline = source.contains("\r\n") ? "\r\n" : "\n"
        hadFinalNewline = source.hasSuffix("\n")
        lines = source.components(separatedBy: newline)
        if hadFinalNewline, lines.last == "" {
            lines.removeLast()
        }
    }

    var renderedSource: String {
        let body = lines.joined(separator: newline)
        return hadFinalNewline || body.isEmpty ? body + newline : body
    }

    mutating func apply(config: Config, baseline: Config) {
        var deviceValues: [(String, String)] = [
            ("input", tomlString(config.device.inputDevice)),
            ("output", tomlString(config.device.outputDevice)),
            ("sample_rate", tomlNumber(config.device.sampleRate)),
            ("bit_depth", String(config.device.bitDepth)),
            ("buffer_size", String(config.device.bufferSize)),
            ("monitor_rate", tomlNumber(config.device.monitorRate)),
            ("peak_hold_ms", tomlNumber(config.device.peakHoldMs)),
        ]
        var removedDeviceKeys: Set<String> = []
        if let micDevice = config.device.micDevice {
            deviceValues.append(("mic", tomlString(micDevice)))
        } else {
            removedDeviceKeys.insert("mic")
        }
        updateSimpleSection(
            .device,
            header: "[device]",
            values: deviceValues,
            removing: removedDeviceKeys
        )
        updateSimpleSection(
            .preamp,
            header: "[preamp]",
            values: [("gain_db", tomlNumber(config.preamp.gainDB))]
        )
        updateOrder(config.effectOrder)
        updateUI(config.ui, baseline: baseline.ui)
        updateEQBands(config.eqBands)
        updateEffects(config.effects, baseline: baseline.effects)
        updateSidechains(config.sidechainRoutes)
    }

    private mutating func updateUI(_ ui: Config.UIConfig, baseline: Config.UIConfig) {
        let header = "[ui]"
        let hasExisting = blocks().contains { $0.section == .ui }
        let differsFromDefault = ui != .default
        guard hasExisting || differsFromDefault else { return }
        let values: [(String, String)] = [
            ("columns", String(ui.columns)),
            ("accent_coral", tomlString(ui.accentCoral)),
            ("accent_yellow", tomlString(ui.accentYellow)),
            ("accent_teal", tomlString(ui.accentTeal)),
            ("accent_charcoal", tomlString(ui.accentCharcoal)),
            ("accent_off_white", tomlString(ui.accentOffWhite)),
            ("multiband_meter_low", tomlString(ui.multibandMeterLow)),
            ("multiband_meter_mid", tomlString(ui.multibandMeterMid)),
            ("multiband_meter_high", tomlString(ui.multibandMeterHigh)),
            ("xy_gain", tomlNumber(ui.xyGain)),
            ("xy_auto_gain", tomlBool(ui.xyAutoGain)),
            ("xy_decay", tomlNumber(ui.xyDecay)),
            ("xy_beam_fade", tomlNumber(ui.xyBeamFade)),
            ("xy_beam", tomlNumber(ui.xyBeam)),
            ("xy_intensity", tomlNumber(ui.xyIntensity)),
            ("xy_samples", String(ui.xySamples)),
            ("xy_connect", tomlBool(ui.xyConnect)),
            ("xy_trail_color", tomlString(ui.xyTrailColor)),
            ("xy_beam_color", tomlString(ui.xyBeamColor)),
            ("spectrum_decay_db", tomlNumber(ui.spectrumDecayDB)),
            ("spectrum_peak_decay_db", tomlNumber(ui.spectrumPeakDecayDB)),
            ("vfd_bar_color", tomlString(ui.vfdBarColor)),
            ("vfd_peak_color", tomlString(ui.vfdPeakColor)),
            ("vfd_bars", String(ui.vfdBars)),
        ]
        updateSimpleSection(.ui, header: header, values: values)
    }

    private mutating func updateSimpleSection(
        _ section: Section,
        header: String,
        values: [(String, String)],
        removing removedKeys: Set<String> = []
    ) {
        guard let block = blocks().first(where: { $0.section == section }) else {
            appendSection(header: header, assignments: values)
            return
        }

        var existing: [String: Int] = [:]
        for index in (block.headerIndex + 1)..<block.endIndex {
            if let key = assignmentKey(lines[index]) {
                existing[key] = index
            }
        }

        let removalIndexes = removedKeys.compactMap { existing[$0] }.sorted(by: >)
        if !removalIndexes.isEmpty {
            for index in removalIndexes { lines.remove(at: index) }
            updateSimpleSection(section, header: header, values: values, removing: [])
            return
        }

        for (key, value) in values {
            if let index = existing[key] {
                lines[index] = replacingAssignmentValue(in: lines[index], with: value)
            }
        }
        let missing = values.filter { existing[$0.0] == nil }
        let insertionIndex = existing.values.max().map { $0 + 1 } ?? block.headerIndex + 1
        lines.insert(contentsOf: missing.map { "\($0.0) = \($0.1)" }, at: insertionIndex)
    }

    private mutating func updateOrder(_ order: [String]) {
        let assignments = order.enumerated().map { index, name in
            (String(index + 1), tomlString(name))
        }
        guard let block = blocks().first(where: { $0.section == .order }) else {
            appendSection(header: "[order]", assignments: assignments)
            return
        }

        let assignmentIndexes = ((block.headerIndex + 1)..<block.endIndex).filter {
            assignmentKey(lines[$0]).flatMap(Int.init) != nil
        }
        let insertion = assignmentIndexes.first ?? block.headerIndex + 1
        for index in assignmentIndexes.reversed() {
            lines.remove(at: index)
        }
        lines.insert(contentsOf: assignments.map { "\($0.0) = \($0.1)" }, at: insertion)
    }

    private mutating func updateEQBands(_ bands: [Config.EQBand]) {
        var eqBlocks = blocks().filter { $0.section == .eqBand }
        let commonCount = min(eqBlocks.count, bands.count)
        for index in 0..<commonCount {
            // A hand-written band may omit defaulted keys. Updating it can
            // insert lines and shift every later block, so re-scan each time.
            let block = blocks().filter { $0.section == .eqBand }[index]
            updateAssignments(
                in: block,
                values: eqAssignments(bands[index]),
                removing: []
            )
        }

        // Re-scan after in-place insertions shifted later block offsets.
        eqBlocks = blocks().filter { $0.section == .eqBand }
        if eqBlocks.count > bands.count {
            for block in eqBlocks.dropFirst(bands.count).reversed() {
                // Delete the complete active band so unknown assignments cannot
                // become active keys in the preceding section. Preserve only
                // blank/comment trivia (including commented-out band examples).
                let trivia = lines[(block.headerIndex + 1)..<block.endIndex].filter {
                    let trimmed = $0.trimmingCharacters(in: .whitespaces)
                    return trimmed.isEmpty || trimmed.hasPrefix("#")
                }
                lines.replaceSubrange(block.headerIndex..<block.endIndex, with: trivia)
            }
        }

        eqBlocks = blocks().filter { $0.section == .eqBand }
        if bands.count > eqBlocks.count {
            let insertion: Int
            if let last = eqBlocks.last {
                insertion = last.endIndex
            } else if let firstEffect = blocks().first(where: {
                if case .effect = $0.section { return true }
                return false
            }) {
                insertion = firstEffect.headerIndex
            } else {
                insertion = lines.count
            }
            var newLines: [String] = []
            if insertion > 0, !lines[insertion - 1].isEmpty { newLines.append("") }
            for band in bands.dropFirst(eqBlocks.count) {
                newLines.append("[[eq.band]]")
                newLines += eqAssignments(band).map { "\($0.0) = \($0.1)" }
                newLines.append("")
            }
            lines.insert(contentsOf: newLines, at: insertion)
        }
    }

    private mutating func updateEffects(
        _ effects: [String: Config.EffectConfig],
        baseline: [String: Config.EffectConfig]
    ) {
        let removedLabels = Set(baseline.keys).subtracting(effects.keys)
        for block in blocks().filter({ block in
            if case .effect(let label) = block.section { return removedLabels.contains(label) }
            return false
        }).reversed() {
            let trivia = lines[(block.headerIndex + 1)..<block.endIndex].filter {
                let trimmed = $0.trimmingCharacters(in: .whitespaces)
                return trimmed.isEmpty || trimmed.hasPrefix("#")
            }
            lines.replaceSubrange(block.headerIndex..<block.endIndex, with: trivia)
        }

        for label in effects.keys.sorted() {
            guard let effect = effects[label] else { continue }
            let section = Section.effect(label)
            let existingBlock = blocks().first { $0.section == section }
            var values: [(String, String)] = [("enabled", effect.enabled ? "true" : "false")]
            if let type = effect.effectType {
                values.append(("type", tomlString(type)))
            }
            if let displayName = effect.name, !displayName.isEmpty {
                values.append(("name", tomlString(displayName)))
            }
            if effect.preGainDB != 0 || existingBlock.map({ blockContains($0, key: "pre_gain_db") }) == true {
                values.append(("pre_gain_db", tomlNumber(effect.preGainDB)))
            }
            values += effect.parameters.keys.sorted().compactMap { key in
                effect.parameters[key].map { (key, tomlNumber($0)) }
            }

            let old = baseline[label]
            var removedKeys = Set(old?.parameters.keys.map { $0 } ?? []).subtracting(effect.parameters.keys)
            if (effect.effectType ?? label) == "true_multiband_compressor" {
                removedKeys.formUnion(["crossover_1", "crossover_2", "crossover_3"])
            }
            if (effect.effectType ?? label) == "auto_gain" {
                removedKeys.insert("guard_ceiling_db")
            }
            if effect.effectType == nil { removedKeys.insert("type") }
            if effect.name == nil || effect.name?.isEmpty == true {
                removedKeys.insert("name")
            }
            if effect.preGainDB == 0, existingBlock.map({ blockContains($0, key: "pre_gain_db") }) != true {
                removedKeys.insert("pre_gain_db")
            }
            updateSimpleSection(
                section,
                header: "[effects.\(label)]",
                values: values,
                removing: removedKeys
            )
        }
    }

    private mutating func updateSidechains(_ routes: [Config.SidechainRoute]) {
        var routeBlocks = blocks().filter { $0.section == .sidechain }
        let commonCount = min(routeBlocks.count, routes.count)
        for index in 0..<commonCount {
            let block = blocks().filter { $0.section == .sidechain }[index]
            updateAssignments(
                in: block,
                values: sidechainAssignments(routes[index]),
                removing: []
            )
        }

        routeBlocks = blocks().filter { $0.section == .sidechain }
        if routeBlocks.count > routes.count {
            for block in routeBlocks.dropFirst(routes.count).reversed() {
                let trivia = lines[(block.headerIndex + 1)..<block.endIndex].filter {
                    let trimmed = $0.trimmingCharacters(in: .whitespaces)
                    return trimmed.isEmpty || trimmed.hasPrefix("#")
                }
                lines.replaceSubrange(block.headerIndex..<block.endIndex, with: trivia)
            }
        }

        routeBlocks = blocks().filter { $0.section == .sidechain }
        if routes.count > routeBlocks.count {
            var newLines: [String] = []
            if !lines.isEmpty, lines.last != "" { newLines.append("") }
            for route in routes.dropFirst(routeBlocks.count) {
                newLines.append("[[sidechain]]")
                newLines += sidechainAssignments(route).map { "\($0.0) = \($0.1)" }
                newLines.append("")
            }
            lines.append(contentsOf: newLines)
        }
    }

    private mutating func updateAssignments(
        in block: Block,
        values: [(String, String)],
        removing removed: Set<String>
    ) {
        var existing: [String: Int] = [:]
        for index in (block.headerIndex + 1)..<block.endIndex {
            if let key = assignmentKey(lines[index]) { existing[key] = index }
        }
        for index in removed.compactMap({ existing[$0] }).sorted(by: >) {
            lines.remove(at: index)
        }
        var insertion = existing.values.max().map { $0 + 1 } ?? block.headerIndex + 1
        for (key, value) in values {
            if let index = existing[key], index < lines.count {
                lines[index] = replacingAssignmentValue(in: lines[index], with: value)
            } else {
                lines.insert("\(key) = \(value)", at: insertion)
                insertion += 1
            }
        }
    }

    private func eqAssignments(_ band: Config.EQBand) -> [(String, String)] {
        [
            ("type", tomlString(band.filterType)),
            ("frequency", tomlNumber(band.frequency)),
            ("gain_db", tomlNumber(band.gainDB)),
            ("bandwidth", tomlNumber(band.bandwidth)),
        ]
    }

    private func sidechainAssignments(_ route: Config.SidechainRoute) -> [(String, String)] {
        [
            ("source", tomlString(route.source)),
            ("source_metric", tomlString(route.sourceMetric)),
            ("target", tomlString(route.target)),
            ("parameter", tomlString(route.parameter)),
            ("amount_percent", tomlNumber(route.amountPercent)),
            ("invert", tomlBool(route.inverted)),
            ("attack_ms", tomlNumber(route.attackMs)),
            ("release_ms", tomlNumber(route.releaseMs)),
        ]
    }

    private mutating func appendSection(header: String, assignments: [(String, String)]) {
        if !lines.isEmpty, lines.last != "" { lines.append("") }
        lines.append(header)
        lines += assignments.map { "\($0.0) = \($0.1)" }
    }

    private func blockContains(_ block: Block, key: String) -> Bool {
        ((block.headerIndex + 1)..<block.endIndex).contains {
            assignmentKey(lines[$0]) == key
        }
    }

    private func blocks() -> [Block] {
        let headers: [(Int, Section)] = lines.enumerated().compactMap { index, line in
            parseSectionHeader(line).map { (index, $0) }
        }
        return headers.enumerated().map { offset, entry in
            Block(
                section: entry.1,
                headerIndex: entry.0,
                endIndex: offset + 1 < headers.count ? headers[offset + 1].0 : lines.count
            )
        }
    }

    private func parseSectionHeader(_ line: String) -> Section? {
        var value = line.trimmingCharacters(in: .whitespaces)
        if let commentOffset = inlineCommentOffset(in: value) {
            let index = value.index(value.startIndex, offsetBy: commentOffset)
            value = String(value[..<index]).trimmingCharacters(in: .whitespaces)
        }
        if value == "[[eq.band]]" { return .eqBand }
        if value == "[[sidechain]]" { return .sidechain }
        guard value.hasPrefix("["), value.hasSuffix("]"), !value.hasPrefix("[[") else { return nil }
        let name = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
        switch name {
        case "device": return .device
        case "preamp": return .preamp
        case "order": return .order
        case "ui": return .ui
        default:
            if name.hasPrefix("effects.") {
                return .effect(String(name.dropFirst("effects.".count)))
            }
            return .other(name)
        }
    }

    private func assignmentKey(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("#"), let equals = trimmed.firstIndex(of: "=") else {
            return nil
        }
        let key = trimmed[..<equals].trimmingCharacters(in: .whitespaces)
        return key.isEmpty ? nil : key
    }

    private func replacingAssignmentValue(in line: String, with value: String) -> String {
        guard let equals = line.firstIndex(of: "=") else { return line }
        let afterEquals = line.index(after: equals)
        let suffix = String(line[afterEquals...])
        let commentOffset = inlineCommentOffset(in: suffix)
        let comment: String
        if let commentOffset {
            let index = suffix.index(suffix.startIndex, offsetBy: commentOffset)
            comment = " " + suffix[index...].trimmingCharacters(in: .whitespaces)
        } else {
            comment = ""
        }
        return String(line[...equals]) + " " + value + comment
    }

    private func inlineCommentOffset(in value: String) -> Int? {
        var inQuotes = false
        var escaping = false
        for (offset, character) in value.enumerated() {
            if escaping {
                escaping = false
            } else if character == "\\", inQuotes {
                escaping = true
            } else if character == "\"" {
                inQuotes.toggle()
            } else if character == "#", !inQuotes {
                return offset
            }
        }
        return nil
    }

    private func tomlBool(_ value: Bool) -> String {
        value ? "true" : "false"
    }

    private func tomlString(_ value: String) -> String {
        let escaped =
            value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }

    private func tomlNumber(_ value: Double) -> String {
        guard value.isFinite else { return "0.0" }
        if value == 0 { return "0.0" }
        return String(format: "%.17g", locale: Locale(identifier: "en_US_POSIX"), value)
    }
}
