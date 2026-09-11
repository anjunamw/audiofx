import Foundation

struct TOMLParser {
    private var root: [String: TOMLValue] = [:]
    private var arrayOfTables: [String: [[String: TOMLValue]]] = [:]
    static func parse(contentsOf path: String) throws -> Config {
        guard FileManager.default.fileExists(atPath: path) else {
            throw TOMLError.fileNotFound(path)
        }
        let content = try String(contentsOfFile: path, encoding: .utf8)
        return try parse(source: content)
    }

    static func parse(source: String) throws -> Config {
        var parser = TOMLParser()
        try parser.parseContent(source)
        return try parser.buildConfig()
    }
    private mutating func parseContent(_ content: String) throws {
        let lines = content.components(separatedBy: .newlines)
        var currentSection: String?
        var currentTable: [String: TOMLValue]?
        var currentArrayTableKey: String?
        for (lineNumber, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }
            // TOML permits comments after table headers. Strip them with the
            // same quote-aware scanner used for assignment values so a '#'
            // inside a quoted value is never mistaken for a comment.
            let structuralLine = stripInlineComment(line)
            // Array of tables: [[section.item]]
            if structuralLine.hasPrefix("[[") && structuralLine.hasSuffix("]]") {
                // Flush previous array table entry
                if let key = currentArrayTableKey, let table = currentTable {
                    arrayOfTables[key, default: []].append(table)
                }
                let sectionName = String(structuralLine.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
                currentArrayTableKey = sectionName
                currentTable = [:]
                currentSection = nil
                continue
            }
            // Section header: [section] or [section.subsection]
            if structuralLine.hasPrefix("[") && structuralLine.hasSuffix("]") {
                // Flush previous array table entry
                if let key = currentArrayTableKey, let table = currentTable {
                    arrayOfTables[key, default: []].append(table)
                    currentArrayTableKey = nil
                    currentTable = nil
                }
                let sectionName = String(structuralLine.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                currentSection = sectionName
                ensureTableExists(section: sectionName)
                continue
            }
            // Key = value
            guard let equalsIndex = line.firstIndex(of: "=") else {
                throw TOMLError.invalidSyntax(line: lineNumber + 1, message: "expected key = value")
            }
            let key = String(line[line.startIndex..<equalsIndex]).trimmingCharacters(in: .whitespaces)
            let valueStr = String(line[line.index(after: equalsIndex)...]).trimmingCharacters(in: .whitespaces)
            let value = try parseValue(valueStr, line: lineNumber + 1)
            if currentArrayTableKey != nil {
                currentTable?[key] = value
            } else if let section = currentSection {
                setNestedValue(section: section, key: key, value: value)
            } else {
                root[key] = value
            }
        }
        // Flush final array table entry
        if let key = currentArrayTableKey, let table = currentTable {
            arrayOfTables[key, default: []].append(table)
        }
    }
    private func parseValue(_ raw: String, line: Int) throws -> TOMLValue {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        // Strip inline comments (not inside quotes)
        let effective = stripInlineComment(trimmed)
        // String
        if effective.hasPrefix("\"") && effective.hasSuffix("\"") && effective.count >= 2 {
            return .string(try decodeBasicString(String(effective.dropFirst().dropLast()), line: line))
        }
        // Boolean
        if effective == "true" { return .boolean(true) }
        if effective == "false" { return .boolean(false) }
        // Number (float if contains '.', else integer)
        if effective.contains(".") {
            if let d = Double(effective) {
                return .float(d)
            }
        }
        if let i = Int(effective) {
            return .integer(i)
        }
        if let d = Double(effective) {
            return .float(d)
        }
        throw TOMLError.invalidSyntax(line: line, message: "unrecognized value: \(effective)")
    }

    private func decodeBasicString(_ source: String, line: Int) throws -> String {
        var result = ""
        var escaping = false
        for character in source {
            if escaping {
                switch character {
                case "\"": result.append("\"")
                case "\\": result.append("\\")
                case "n": result.append("\n")
                case "r": result.append("\r")
                case "t": result.append("\t")
                default:
                    throw TOMLError.invalidSyntax(line: line, message: "unsupported string escape \\\(character)")
                }
                escaping = false
            } else if character == "\\" {
                escaping = true
            } else {
                result.append(character)
            }
        }
        guard !escaping else {
            throw TOMLError.invalidSyntax(line: line, message: "unterminated string escape")
        }
        return result
    }
    private func stripInlineComment(_ value: String) -> String {
        var inQuote = false
        var escaping = false
        var result: [Character] = []
        for character in value {
            if escaping {
                escaping = false
                result.append(character)
            } else if character == "\\", inQuote {
                escaping = true
                result.append(character)
            } else if character == "\"" {
                inQuote.toggle()
                result.append(character)
            } else if character == "#", !inQuote {
                break
            } else {
                result.append(character)
            }
        }
        return String(result).trimmingCharacters(in: .whitespaces)
    }
    private mutating func setNestedValue(section: String, key: String, value: TOMLValue) {
        let parts = section.split(separator: ".").map(String.init)
        if parts.count == 1 {
            var table = extractTable(from: root[parts[0]]) ?? [:]
            table[key] = value
            root[parts[0]] = .table(table)
        } else if parts.count == 2 {
            var outerTable = extractTable(from: root[parts[0]]) ?? [:]
            var innerTable = extractTable(from: outerTable[parts[1]]) ?? [:]
            innerTable[key] = value
            outerTable[parts[1]] = .table(innerTable)
            root[parts[0]] = .table(outerTable)
        } else if parts.count == 3 {
            var l1 = extractTable(from: root[parts[0]]) ?? [:]
            var l2 = extractTable(from: l1[parts[1]]) ?? [:]
            var l3 = extractTable(from: l2[parts[2]]) ?? [:]
            l3[key] = value
            l2[parts[2]] = .table(l3)
            l1[parts[1]] = .table(l2)
            root[parts[0]] = .table(l1)
        }
    }

    /// Records an explicitly declared table even when it has no assignments.
    /// This matters for an intentionally empty `[order]`: absence selects the
    /// legacy fallback chain, while a present empty table means no stages.
    private mutating func ensureTableExists(section: String) {
        let parts = section.split(separator: ".").map(String.init)
        if parts.count == 1 {
            if root[parts[0]] == nil { root[parts[0]] = .table([:]) }
        } else if parts.count == 2 {
            var outer = extractTable(from: root[parts[0]]) ?? [:]
            if outer[parts[1]] == nil { outer[parts[1]] = .table([:]) }
            root[parts[0]] = .table(outer)
        } else if parts.count == 3 {
            var first = extractTable(from: root[parts[0]]) ?? [:]
            var second = extractTable(from: first[parts[1]]) ?? [:]
            if second[parts[2]] == nil { second[parts[2]] = .table([:]) }
            first[parts[1]] = .table(second)
            root[parts[0]] = .table(first)
        }
    }

    private func extractTable(from value: TOMLValue?) -> [String: TOMLValue]? {
        guard let v = value else { return nil }
        if case .table(let t) = v { return t }
        return nil
    }
    // MARK: - Build Config from parsed data
    private func buildConfig() throws -> Config {
        let device = try buildDeviceConfig()
        let preamp = try buildPreampConfig()
        let eqBands = try buildEQBands()
        let effects = try buildEffects()
        let effectOrder = try buildEffectOrder()
        let ui = try buildUIConfig()
        let sidechainRoutes = try buildSidechainRoutes(effects: effects)
        return Config(
            device: device,
            preamp: preamp,
            eqBands: eqBands,
            effects: effects,
            effectOrder: effectOrder,
            ui: ui,
            sidechainRoutes: sidechainRoutes
        )
    }

    private func buildSidechainRoutes(effects: [String: Config.EffectConfig]) throws -> [Config.SidechainRoute] {
        guard let routeTables = arrayOfTables["sidechain"] else { return [] }
        return try routeTables.enumerated().map { index, table in
            let path = "sidechain[\(index)]"
            guard let source = try checkedString(table, key: "source", path: path), !source.isEmpty else {
                throw TOMLError.missingKey("\(path).source")
            }
            guard let target = try checkedString(table, key: "target", path: path), !target.isEmpty else {
                throw TOMLError.missingKey("\(path).target")
            }
            guard let parameter = try checkedString(table, key: "parameter", path: path), !parameter.isEmpty else {
                throw TOMLError.missingKey("\(path).parameter")
            }
            let sourceMetric =
                try checkedString(table, key: "source_metric", path: path)
                ?? AudioFXSidechainRouting.defaultSourceMetric(sourceID: source, effects: effects)
            let amountPercent = try checkedDouble(table, key: "amount_percent", path: path) ?? 100
            let inverted = try checkedBool(table, key: "invert", path: path) ?? false
            if case .parameter(let key) = AudioFXSidechainSourceMetric(rawValue: sourceMetric), !isSafeBareKey(key) {
                throw TOMLError.invalidValue(key: "\(path).source_metric", message: "expected a TOML-safe parameter identifier after 'parameter:'")
            }
            let attackMs =
                try checkedDouble(table, key: "attack_ms", path: path)
                ?? Config.SidechainRoute.defaultAttackMs
            let releaseMs =
                try checkedDouble(table, key: "release_ms", path: path)
                ?? Config.SidechainRoute.defaultReleaseMs
            for (key, value) in [("source", source), ("target", target), ("parameter", parameter)] where !isSafeBareKey(value) {
                throw TOMLError.invalidValue(key: "\(path).\(key)", message: "expected a TOML-safe stage or parameter identifier")
            }
            guard Config.SidechainRoute.isValidMultiplier(amountPercent / 100) else {
                throw TOMLError.invalidValue(key: "\(path).amount_percent", message: Config.SidechainRoute.amountValidationMessage)
            }
            guard AudioFXSidechainSourceMetric(rawValue: sourceMetric) != nil,
                AudioFXSidechainRouting.sourceMetricIsAvailable(
                    sourceMetric,
                    sourceID: source,
                    effects: effects
                )
            else {
                throw TOMLError.invalidValue(
                    key: "\(path).source_metric",
                    message: "unsupported source metric '\(sourceMetric)' for '\(source)'"
                )
            }
            guard attackMs.isFinite,
                attackMs >= Config.SidechainRoute.minimumAttackMs,
                attackMs <= Config.SidechainRoute.maximumAttackMs
            else {
                throw TOMLError.invalidValue(
                    key: "\(path).attack_ms",
                    message: "expected a finite attack between \(Config.SidechainRoute.minimumAttackMs) and \(Config.SidechainRoute.maximumAttackMs) ms"
                )
            }
            guard releaseMs.isFinite,
                releaseMs >= Config.SidechainRoute.minimumReleaseMs,
                releaseMs <= Config.SidechainRoute.maximumReleaseMs
            else {
                throw TOMLError.invalidValue(
                    key: "\(path).release_ms",
                    message: "expected a finite release between \(Config.SidechainRoute.minimumReleaseMs) and \(Config.SidechainRoute.maximumReleaseMs) ms"
                )
            }
            return Config.SidechainRoute(
                source: source,
                target: target,
                parameter: parameter,
                amountPercent: amountPercent,
                sourceMetric: sourceMetric,
                attackMs: attackMs,
                releaseMs: releaseMs,
                inverted: inverted
            )
        }
    }

    private func buildUIConfig() throws -> Config.UIConfig {
        guard case .table(let table) = root["ui"] else { return .default }
        var config = Config.UIConfig.default
        if let raw = extractDouble(table, key: "columns") {
            guard raw.isFinite, raw.rounded() == raw else {
                throw TOMLError.invalidValue(key: "ui.columns", message: "expected a whole number of columns")
            }
            let value = Int(raw)
            guard (Config.UIConfig.minimumColumns...Config.UIConfig.maximumColumns).contains(value) else {
                throw TOMLError.invalidValue(
                    key: "ui.columns",
                    message: "expected \(Config.UIConfig.minimumColumns)…\(Config.UIConfig.maximumColumns)"
                )
            }
            config.columns = value
        }
        if let value = extractStringOptional(table, key: "accent_coral") {
            try validateHexColor(value, key: "ui.accent_coral")
            config.accentCoral = value
        }
        if let value = extractStringOptional(table, key: "accent_yellow") {
            try validateHexColor(value, key: "ui.accent_yellow")
            config.accentYellow = value
        }
        if let value = extractStringOptional(table, key: "accent_teal") {
            try validateHexColor(value, key: "ui.accent_teal")
            config.accentTeal = value
        }
        if let value = extractStringOptional(table, key: "accent_charcoal") {
            try validateHexColor(value, key: "ui.accent_charcoal")
            config.accentCharcoal = value
        }
        if let value = extractStringOptional(table, key: "accent_off_white") {
            try validateHexColor(value, key: "ui.accent_off_white")
            config.accentOffWhite = value
        }
        if let value = extractStringOptional(table, key: "multiband_meter_low") {
            try validateHexColor(value, key: "ui.multiband_meter_low")
            config.multibandMeterLow = value
        }
        if let value = extractStringOptional(table, key: "multiband_meter_mid") {
            try validateHexColor(value, key: "ui.multiband_meter_mid")
            config.multibandMeterMid = value
        }
        if let value = extractStringOptional(table, key: "multiband_meter_high") {
            try validateHexColor(value, key: "ui.multiband_meter_high")
            config.multibandMeterHigh = value
        }
        if let raw = extractDouble(table, key: "xy_gain") {
            guard raw.isFinite else {
                throw TOMLError.invalidValue(key: "ui.xy_gain", message: "expected a finite number")
            }
            config.xyGain = Config.UIConfig.clampedXYGain(raw)
        }
        if let enabled = try checkedBool(table, key: "xy_auto_gain", path: "ui") {
            config.xyAutoGain = enabled
        }
        if let raw = extractDouble(table, key: "xy_decay") {
            guard raw.isFinite else {
                throw TOMLError.invalidValue(key: "ui.xy_decay", message: "expected a finite number")
            }
            config.xyDecay = Config.UIConfig.clampedXYDecay(raw)
        }
        if let raw = extractDouble(table, key: "xy_beam_fade") {
            guard raw.isFinite else {
                throw TOMLError.invalidValue(key: "ui.xy_beam_fade", message: "expected a finite number")
            }
            config.xyBeamFade = Config.UIConfig.clampedXYBeamFade(raw)
        }
        if let raw = extractDouble(table, key: "xy_beam") {
            guard raw.isFinite else {
                throw TOMLError.invalidValue(key: "ui.xy_beam", message: "expected a finite number")
            }
            config.xyBeam = Config.UIConfig.clampedXYBeam(raw)
        }
        if let raw = extractDouble(table, key: "xy_intensity") {
            guard raw.isFinite else {
                throw TOMLError.invalidValue(key: "ui.xy_intensity", message: "expected a finite number")
            }
            config.xyIntensity = Config.UIConfig.clampedXYIntensity(raw)
        }
        if let raw = extractDouble(table, key: "xy_samples") {
            guard raw.isFinite, raw.rounded() == raw else {
                throw TOMLError.invalidValue(key: "ui.xy_samples", message: "expected a whole number of samples")
            }
            config.xySamples = Config.UIConfig.clampedXYSamples(Int(raw))
        }
        if let flag = try checkedBool(table, key: "xy_connect", path: "ui") {
            config.xyConnect = flag
        }
        if let raw = extractDouble(table, key: "spectrum_decay_db") {
            guard raw.isFinite else {
                throw TOMLError.invalidValue(key: "ui.spectrum_decay_db", message: "expected a finite number")
            }
            config.spectrumDecayDB = Config.UIConfig.clampedSpectrumDecayDB(raw)
        }
        if let raw = extractDouble(table, key: "spectrum_peak_decay_db") {
            guard raw.isFinite else {
                throw TOMLError.invalidValue(key: "ui.spectrum_peak_decay_db", message: "expected a finite number")
            }
            config.spectrumPeakDecayDB = Config.UIConfig.clampedSpectrumPeakDecayDB(raw)
        }
        if let value = extractStringOptional(table, key: "xy_trail_color") {
            try validateHexColor(value, key: "ui.xy_trail_color")
            config.xyTrailColor = value
        }
        if let value = extractStringOptional(table, key: "xy_beam_color") {
            try validateHexColor(value, key: "ui.xy_beam_color")
            config.xyBeamColor = value
        }
        if let value = extractStringOptional(table, key: "vfd_bar_color") {
            try validateHexColor(value, key: "ui.vfd_bar_color")
            config.vfdBarColor = value
        }
        if let value = extractStringOptional(table, key: "vfd_peak_color") {
            try validateHexColor(value, key: "ui.vfd_peak_color")
            config.vfdPeakColor = value
        }
        if let raw = extractDouble(table, key: "vfd_bars") {
            guard raw.isFinite, raw.rounded() == raw else {
                throw TOMLError.invalidValue(key: "ui.vfd_bars", message: "expected a whole number of bars")
            }
            config.vfdBars = Config.UIConfig.clampedVFDBars(Int(raw))
        }
        return config
    }

    private func validateHexColor(_ value: String, key: String) throws {
        let scalars = value.unicodeScalars
        guard scalars.first == "#" else {
            throw TOMLError.invalidValue(key: key, message: "expected an #rrggbb color string")
        }
        let digits = Array(scalars.dropFirst())
        guard digits.count == 6 else {
            throw TOMLError.invalidValue(key: key, message: "expected exactly six hexadecimal digits after #")
        }
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        for scalar in digits {
            guard hex.contains(scalar) else {
                throw TOMLError.invalidValue(key: key, message: "expected only hexadecimal digits after #")
            }
        }
    }
    private func buildEffectOrder() throws -> [String] {
        let fallback: [String] = [
            "auto_gain", "high_pass", "low_pass", "preamp", "bass_mono", "tube_warmth", "eq",
            "band_pass_filter", "high_shelf_filter", "low_shelf_filter",
            "multiband_compressor", "parametric_eq", "nband_eq", "graphic_eq",
            "filter", "dynamics_processor", "delay", "sample_delay",
            "pitch", "reverb", "reverb2", "stereo_width", "sound_isolation", "peak_limiter",
        ]
        guard case .table(let orderTable) = root["order"] else { return fallback }
        var indexed: [(Int, String)] = []
        for (key, value) in orderTable {
            guard let position = Int(key), position >= 0 else {
                throw TOMLError.invalidValue(key: "order.\(key)", message: "expected a non-negative integer position")
            }
            guard case .string(let name) = value, !name.isEmpty else {
                throw TOMLError.typeMismatch(key: "order.\(key)", expected: "non-empty string")
            }
            indexed.append((position, name))
        }
        guard !indexed.isEmpty else { return [] }
        indexed.sort { $0.0 < $1.0 }
        let names = indexed.map { $0.1 }
        guard Set(names).count == names.count else {
            throw TOMLError.invalidValue(key: "order", message: "each processing stage may appear only once")
        }
        return names
    }
    private func buildDeviceConfig() throws -> Config.DeviceConfig {
        guard case .table(let deviceTable) = root["device"] else {
            throw TOMLError.missingKey("device")
        }
        let input = try extractString(deviceTable, key: "input", section: "device")
        let output = try extractString(deviceTable, key: "output", section: "device")
        let sampleRate = extractDouble(deviceTable, key: "sample_rate") ?? 48000.0
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw TOMLError.invalidValue(key: "device.sample_rate", message: "expected a finite number greater than zero")
        }

        let bitDepthValue = extractDouble(deviceTable, key: "bit_depth") ?? 32.0
        guard bitDepthValue.isFinite,
            bitDepthValue.rounded() == bitDepthValue,
            [16.0, 24.0, 32.0].contains(bitDepthValue)
        else {
            throw TOMLError.invalidValue(
                key: "device.bit_depth",
                message: "expected a supported HAL/output depth (16, 24, or 32); compatible 32-bit Float device formats are supported"
            )
        }
        let bitDepth = UInt32(bitDepthValue)

        let bufferSizeValue = extractDouble(deviceTable, key: "buffer_size") ?? 512.0
        guard bufferSizeValue.isFinite,
            bufferSizeValue.rounded() == bufferSizeValue,
            bufferSizeValue >= 1,
            bufferSizeValue <= Double(UInt32.max)
        else {
            throw TOMLError.invalidValue(key: "device.buffer_size", message: "expected a positive whole number of frames")
        }
        let bufferSize = UInt32(bufferSizeValue)
        let monitorRate = extractDouble(deviceTable, key: "monitor_rate") ?? Config.DeviceConfig.monitorRateDefault
        let peakHoldMs = extractDouble(deviceTable, key: "peak_hold_ms") ?? 1500.0
        guard monitorRate.isFinite, monitorRate > 0 else {
            throw TOMLError.invalidValue(key: "device.monitor_rate", message: "expected a finite number greater than zero")
        }
        guard peakHoldMs.isFinite, peakHoldMs >= 0 else {
            throw TOMLError.invalidValue(key: "device.peak_hold_ms", message: "expected a finite non-negative duration")
        }
        let micDevice = extractStringOptional(deviceTable, key: "mic").flatMap { $0.isEmpty ? nil : $0 }
        return Config.DeviceConfig(
            inputDevice: input, outputDevice: output, sampleRate: sampleRate, bitDepth: bitDepth, bufferSize: bufferSize, monitorRate: monitorRate, peakHoldMs: peakHoldMs, micDevice: micDevice)
    }
    private func buildPreampConfig() throws -> Config.PreampConfig {
        guard case .table(let preampTable) = root["preamp"] else {
            throw TOMLError.missingKey("preamp")
        }
        let gainDB = extractDouble(preampTable, key: "gain_db") ?? 0.0
        guard gainDB.isFinite else {
            throw TOMLError.invalidValue(key: "preamp.gain_db", message: "expected a finite number")
        }
        return Config.PreampConfig(gainDB: gainDB)
    }
    private func buildEQBands() throws -> [Config.EQBand] {
        guard let bands = arrayOfTables["eq.band"] else { return [] }
        let filterTypes: Set<String> = [
            "parametric", "low_shelf", "high_shelf", "low_pass", "high_pass",
            "band_pass", "band_stop", "resonant_low_shelf", "resonant_high_shelf",
            "resonant_low_pass", "resonant_high_pass",
        ]
        return try bands.enumerated().map { index, table in
            let path = "eq.band[\(index)]"
            let frequency = try checkedDouble(table, key: "frequency", path: path) ?? 1000.0
            let gainDB = try checkedDouble(table, key: "gain_db", path: path) ?? 0.0
            let bandwidth = try checkedDouble(table, key: "bandwidth", path: path) ?? 1.0
            let filterType = try checkedString(table, key: "type", path: path) ?? "parametric"
            guard frequency.isFinite, frequency > 0 else {
                throw TOMLError.invalidValue(key: "\(path).frequency", message: "expected a finite frequency greater than zero")
            }
            guard gainDB.isFinite else {
                throw TOMLError.invalidValue(key: "\(path).gain_db", message: "expected a finite number")
            }
            guard bandwidth.isFinite, bandwidth > 0 else {
                throw TOMLError.invalidValue(key: "\(path).bandwidth", message: "expected a finite bandwidth greater than zero")
            }
            guard filterTypes.contains(filterType) else {
                throw TOMLError.invalidValue(key: "\(path).type", message: "unknown EQ filter type '\(filterType)'")
            }
            return Config.EQBand(frequency: frequency, gainDB: gainDB, bandwidth: bandwidth, filterType: filterType)
        }
    }
    private func buildEffects() throws -> [String: Config.EffectConfig] {
        guard case .table(let effectsTable) = root["effects"] else { return [:] }
        var result: [String: Config.EffectConfig] = [:]
        // Reserved keys are consumed structurally and must not be forwarded to
        // AU parameter application. `pre_gain_db` is synthesized by inserting
        // a gain-only parametric EQ node ahead of the effect, so effects without a
        // native Pre-Gain parameter can still be driven by a config value.
        // `type` names the AU to instantiate when the table label is not itself
        // an effect type, enabling multiple instances of one effect.
        let reservedKeys: Set<String> = ["enabled", "pre_gain_db", "type", "name"]
        for (name, value) in effectsTable {
            guard case .table(let effectTable) = value else { continue }
            guard isSafeBareKey(name) else {
                throw TOMLError.invalidValue(key: "effects.\(name)", message: "effect instance names may contain only letters, digits, '_' and '-'")
            }
            let path = "effects.\(name)"
            let enabled = try checkedBool(effectTable, key: "enabled", path: path) ?? true
            let preGainDB = try checkedDouble(effectTable, key: "pre_gain_db", path: path) ?? 0.0
            let effectType = try checkedString(effectTable, key: "type", path: path)
            let displayName = try checkedString(effectTable, key: "name", path: path)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap { $0.isEmpty ? nil : $0 }
            guard preGainDB.isFinite else {
                throw TOMLError.invalidValue(key: "\(path).pre_gain_db", message: "expected a finite number")
            }
            if let effectType, !isSafeBareKey(effectType) {
                throw TOMLError.invalidValue(key: "\(path).type", message: "expected a TOML-safe built-in effect type")
            }
            var parameters: [String: Double] = [:]
            for (k, v) in effectTable where !reservedKeys.contains(k) {
                if let d = toDouble(v) {
                    guard d.isFinite else {
                        throw TOMLError.invalidValue(key: "\(path).\(k)", message: "effect parameters must be finite")
                    }
                    parameters[k] = d
                } else {
                    throw TOMLError.typeMismatch(key: "\(path).\(k)", expected: "number")
                }
            }
            let resolvedType = effectType ?? name
            if resolvedType == "true_multiband_compressor" {
                migrateLegacyTrueMultibandParameters(&parameters)
            }
            if resolvedType == "auto_gain" {
                migrateLegacyAutoGainParameters(&parameters)
            }
            if resolvedType == "stereo_width" {
                migrateLegacyStereoWidthParameters(&parameters)
            }
            result[name] = Config.EffectConfig(
                enabled: enabled,
                preGainDB: preGainDB,
                effectType: effectType,
                parameters: parameters,
                name: displayName
            )
        }
        return result
    }

    /// The original four-band AU described adjacent ranges with three
    /// crossovers. Preserve those documents by materializing the equivalent
    /// explicit start/end schema consumed by the range-addressed AU.
    private func migrateLegacyTrueMultibandParameters(_ parameters: inout [String: Double]) {
        let legacyKeys = ["crossover_1", "crossover_2", "crossover_3"]
        guard legacyKeys.contains(where: { parameters[$0] != nil }) else { return }
        let c1 = parameters["crossover_1"] ?? 120
        let c2 = parameters["crossover_2"] ?? 900
        let c3 = parameters["crossover_3"] ?? 4_000
        let ranges: [(Double, Double)] = [(20, c1), (c1, c2), (c2, c3), (c3, 20_000)]
        parameters["band_count"] = parameters["band_count"] ?? 4
        for (index, range) in ranges.enumerated() {
            let number = index + 1
            parameters["start_\(number)"] = parameters["start_\(number)"] ?? range.0
            parameters["end_\(number)"] = parameters["end_\(number)"] ?? range.1
        }
        for key in legacyKeys {
            parameters.removeValue(forKey: key)
        }
    }

    /// `guard_ceiling_db` is the previous name of the hard peak ceiling now
    /// stored as `maximum_db`. An omitted `mean_db` equals `target_db` so
    /// existing single-setpoint documents keep a zero-width hold window.
    /// `pid_kp` becomes `speed`; Ki/Kd are derived from Speed at render time.
    private func migrateLegacyAutoGainParameters(_ parameters: inout [String: Double]) {
        if parameters["maximum_db"] == nil, let ceiling = parameters["guard_ceiling_db"] {
            parameters["maximum_db"] = ceiling
        }
        parameters.removeValue(forKey: "guard_ceiling_db")
        if parameters["mean_db"] == nil, let target = parameters["target_db"] {
            parameters["mean_db"] = target
        }
        if parameters["speed"] == nil, let kp = parameters["pid_kp"] {
            parameters["speed"] = kp
        }
        if parameters["averaging_time"] == nil {
            parameters["averaging_time"] = 3
        }
        parameters.removeValue(forKey: "pid_kp")
        parameters.removeValue(forKey: "pid_ki")
        parameters.removeValue(forKey: "pid_kd")
    }

    /// `bass_mono_frequency` was a forced-mono crossover. It is now the low
    /// edge of the width-enhancement band (`enhancement_low_hz`); side energy
    /// outside that band is left at unity width.
    private func migrateLegacyStereoWidthParameters(_ parameters: inout [String: Double]) {
        if parameters["enhancement_low_hz"] == nil, let cutoff = parameters["bass_mono_frequency"] {
            parameters["enhancement_low_hz"] = cutoff
        }
        parameters.removeValue(forKey: "bass_mono_frequency")
        if parameters["enhancement_high_hz"] == nil {
            parameters["enhancement_high_hz"] = 20_000
        }
        if parameters["speed"] == nil {
            parameters["speed"] = 0.2
        }
    }
    // MARK: - Value extraction helpers
    private func extractString(_ table: [String: TOMLValue], key: String, section: String) throws -> String {
        guard let val = table[key] else {
            throw TOMLError.missingKey("\(section).\(key)")
        }
        if case .string(let s) = val { return s }
        throw TOMLError.typeMismatch(key: "\(section).\(key)", expected: "string")
    }
    private func extractStringOptional(_ table: [String: TOMLValue], key: String) -> String? {
        guard let val = table[key] else { return nil }
        if case .string(let s) = val { return s }
        return nil
    }
    private func extractDouble(_ table: [String: TOMLValue], key: String) -> Double? {
        guard let val = table[key] else { return nil }
        return toDouble(val)
    }
    private func extractBool(_ table: [String: TOMLValue], key: String) -> Bool? {
        guard let val = table[key] else { return nil }
        if case .boolean(let b) = val { return b }
        return nil
    }
    private func checkedDouble(_ table: [String: TOMLValue], key: String, path: String) throws -> Double? {
        guard let value = table[key] else { return nil }
        guard let number = toDouble(value) else {
            throw TOMLError.typeMismatch(key: "\(path).\(key)", expected: "number")
        }
        return number
    }
    private func checkedString(_ table: [String: TOMLValue], key: String, path: String) throws -> String? {
        guard let value = table[key] else { return nil }
        guard case .string(let string) = value else {
            throw TOMLError.typeMismatch(key: "\(path).\(key)", expected: "string")
        }
        return string
    }
    private func checkedBool(_ table: [String: TOMLValue], key: String, path: String) throws -> Bool? {
        guard let value = table[key] else { return nil }
        guard case .boolean(let boolean) = value else {
            throw TOMLError.typeMismatch(key: "\(path).\(key)", expected: "boolean")
        }
        return boolean
    }
    private func isSafeBareKey(_ value: String) -> Bool {
        !value.isEmpty
            && value.unicodeScalars.allSatisfy { scalar in
                CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-"
            }
    }
    private func toDouble(_ value: TOMLValue) -> Double? {
        switch value {
        case .float(let d): return d
        case .integer(let i): return Double(i)
        default: return nil
        }
    }
}
