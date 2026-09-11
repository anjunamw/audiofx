import AppKit
import Foundation

// MARK: - Metadata-driven effect page

@MainActor
final class AudioFXEffectPageViewController: AudioFXScrollablePageViewController, AudioFXEditorPage,
    AudioFXLiveMeteringPage, NSTextFieldDelegate
{
    let model: AudioFXEditorModel
    let instanceID: String
    let descriptor: EffectDescriptor
    let enabledSwitch = NSSwitch()
    let nameField = NSTextField(string: "")
    let instanceLabel = NSTextField(labelWithString: "")
    let availabilityLabel = NSTextField(labelWithString: "")
    let sidechainLabel = NSTextField(labelWithString: "")
    let preGainControl: AudioFXParameterControl
    var parameterControls: [String: AudioFXParameterControl] = [:]
    let meterStrip = AudioFXStageMeterStripView()
    let spectrumView = AudioFXSpectrumView()
    var transferView: AudioFXTransferCurveView?
    var gainReductionView: AudioFXGainReductionBarsView?
    var standardControls: [String: AudioFXParameterControl] = [:]
    var standardBandHeaders: [Int: NSTextField] = [:]
    var trueMultibandTabButtons: [NSButton] = []
    var trueMultibandBandContainers: [NSView] = []
    var selectedTrueMultibandBand = 0
    var trueMultibandBlinkOn = true
    nonisolated(unsafe) var trueMultibandBlinkTimer: Timer?
    var latestOperatingPoints: [(inputDB: Float?, gainReductionDB: Float?)] = []
    var liveSidechainEffect: Config.EffectConfig?
    var isSynchronizing = false

    var translationUnit: DynamicsTranslationUnit? {
        switch descriptor.typeID {
        case "multiband_compressor": return .multibandCompressor
        case "dynamics_processor": return .dynamicsProcessor
        default: return nil
        }
    }

    var showsTransferCurve: Bool {
        ["multiband_compressor", "true_multiband_compressor", "dynamics_processor", "peak_limiter"]
            .contains(descriptor.typeID)
    }

    var usesBandMeters: Bool {
        ["multiband_compressor", "true_multiband_compressor"].contains(descriptor.typeID)
    }

    var liveMeterFocusStageID: String? { instanceID }

    override func makeRightDockedMeter() -> AudioFXStageMeterStripView? { meterStrip }

    func updateLiveMeters(_ snapshot: LevelsWindowSnapshot) {
        updateSidechainVisualization(snapshot)
        guard let index = snapshot.rows.firstIndex(where: { $0.stageID == instanceID }) else {
            meterStrip.update(nil)
            spectrumView.markIdle()
            latestOperatingPoints = []
            refreshGainReductionBars(row: nil)
            rebuildTransferCurves()
            return
        }
        let row = snapshot.rows[index]
        let previous = index > 0 ? snapshot.rows[index - 1] : nil
        meterStrip.update(
            AudioFXStageMeterReading(
                inputRMSDB: previous?.rmsDB,
                inputPeakDB: previous?.peakDB,
                outputRMSDB: row.rmsDB,
                outputPeakDB: row.peakDB,
                changeKind: row.changeKind,
                changeDB: row.changeDB,
                inputRMSLeftDB: previous?.rmsLeftDB,
                inputRMSRightDB: previous?.rmsRightDB,
                inputPeakLeftDB: previous?.peakLeftDB,
                inputPeakRightDB: previous?.peakRightDB,
                outputRMSLeftDB: row.rmsLeftDB,
                outputRMSRightDB: row.rmsRightDB,
                outputPeakLeftDB: row.peakLeftDB,
                outputPeakRightDB: row.peakRightDB,
                gainReductionLeftDB: row.gainReductionLeftDB,
                gainReductionRightDB: row.gainReductionRightDB
            ))
        if let spectrum = snapshot.spectrum, spectrum.stageID == instanceID {
            spectrumView.update(
                preBinsDB: spectrum.preBinsDB,
                postBinsDB: spectrum.postBinsDB,
                binFrequencies: spectrum.binFrequencies
            )
        } else {
            spectrumView.markIdle()
        }
        if usesBandMeters {
            latestOperatingPoints = row.bands.map { ($0.inputDB, $0.gainReductionDB) }
        } else {
            latestOperatingPoints = [(previous?.rmsDB, row.gainReductionDB)]
        }
        refreshGainReductionBars(row: row)
        rebuildTransferCurves()
    }

    init(
        model: AudioFXEditorModel,
        instanceID: String,
        descriptor: EffectDescriptor,
        columns: Int = 2
    ) {
        self.model = model
        self.instanceID = instanceID
        self.descriptor = descriptor
        preGainControl = AudioFXParameterControl(
            descriptor: EffectInstanceControlDescriptor.audioFXDefaults.preGain,
            value: 0
        )
        let pageTitle = AudioFXDisplayFormatter.instanceDisplayName(
            instanceID: instanceID,
            typeID: descriptor.typeID,
            customName: model.config.effects[instanceID]?.name,
            typeLabel: descriptor.label
        )
        let instanceNote = "\(descriptor.summary) Stable instance ID: \(instanceID)."
        super.init(title: pageTitle, subtitle: instanceNote)
        parameterColumnCount = min(
            max(columns, Config.UIConfig.minimumColumns),
            Config.UIConfig.maximumColumns
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        trueMultibandBlinkTimer?.invalidate()
    }

    override func loadView() {
        super.loadView()
        addFullWidth(makeInstanceCard())
        addFullWidth(makeLiveSignalSection())
        if let standardSection = makeStandardDynamicsSection() {
            addFullWidth(standardSection)
        }
        addFullWidth(makeParametersSection())
        updateFromModel()
    }

    func updateFromModel() {
        guard isViewLoaded else { return }
        liveSidechainEffect = nil
        let effect = model.effectConfiguration(instanceID: instanceID, descriptor: descriptor)
        isSynchronizing = true
        enabledSwitch.state = effect.enabled ? .on : .off
        nameField.stringValue = effect.name ?? ""
        nameField.placeholderString = AudioFXDisplayFormatter.instanceDisplayName(
            instanceID: instanceID,
            typeID: descriptor.typeID,
            customName: nil,
            typeLabel: descriptor.label
        )
        let displayName = AudioFXDisplayFormatter.instanceDisplayName(
            instanceID: instanceID,
            typeID: descriptor.typeID,
            customName: effect.name,
            typeLabel: descriptor.label
        )
        headingLabel?.stringValue = displayName
        title = displayName
        instanceLabel.stringValue = "ID: \(instanceID)"
        instanceLabel.toolTip = instanceID
        preGainControl.setValue(effect.preGainDB)
        sidechainLabel.isHidden = true
        for parameter in descriptor.parameters {
            parameterControls[parameter.key]?.setValue(
                resolvedValue(effect, parameter: parameter) ?? parameter.defaultValue
            )
        }
        synchronizeStandardControls(with: effect)
        synchronizeTrueMultibandTabs(with: effect)
        isSynchronizing = false
        refreshResponseOverlay(with: effect)
        rebuildTransferCurves()
        if !effect.enabled {
            meterStrip.update(nil)
            spectrumView.markIdle()
        }
    }

}
