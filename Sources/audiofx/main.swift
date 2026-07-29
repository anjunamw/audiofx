import Foundation
// MARK: - Argument Parsing
struct Arguments {
    var configPath: String?
    var listDevices: Bool = false
    var listFormats: String?
    var listParams: String?
    var verbose: Bool = false
    var monitor: Bool = false
    var daemon: Bool = false
    var uiPreview: Bool = false
    var doctor: Bool = false
    var probeInput: String?
    var probeSystemAudio: Bool = false
}
func parseArguments(tolerateUnknown: Bool) -> Arguments {
    var args = Arguments()
    let argv = CommandLine.arguments
    func failMissingValue(_ option: String) -> Never {
        var stderr = FileHandle.standardError
        print("Missing required value after \(option)", to: &stderr)
        printUsage()
        exit(2)
    }
    var i = 1
    while i < argv.count {
        switch argv[i] {
        case "--config":
            guard i + 1 < argv.count else { failMissingValue("--config") }
            i += 1
            args.configPath = argv[i]
        case "--list-devices":
            args.listDevices = true
        case "--list-formats":
            guard i + 1 < argv.count else { failMissingValue("--list-formats") }
            i += 1
            args.listFormats = argv[i]
        case "--list-params":
            guard i + 1 < argv.count else { failMissingValue("--list-params") }
            i += 1
            args.listParams = argv[i]
        case "--verbose":
            args.verbose = true
        case "--monitor":
            args.monitor = true
        case "--daemon":
            args.daemon = true
        case "--ui-preview":
            args.uiPreview = true
        case "--doctor":
            args.doctor = true
        case "--probe-input":
            guard i + 1 < argv.count else { failMissingValue("--probe-input") }
            i += 1
            args.probeInput = argv[i]
        case "--probe-system-audio":
            args.probeSystemAudio = true
        case "--help", "-h":
            printUsage()
            exit(0)
        default:
            // A bundled launch must not die on launcher-injected arguments
            // (LaunchServices historically appended -psn_… process serials).
            if tolerateUnknown {
                print("[audiofx] Ignoring unrecognized launch argument: \(argv[i])")
            } else {
                var stderr = FileHandle.standardError
                print("Unknown argument: \(argv[i])", to: &stderr)
                printUsage()
                exit(1)
            }
        }
        i += 1
    }
    return args
}
func printUsage() {
    print("""
    Usage: audiofx [options]
    Options:
      --config <path>         Path to config.toml (default: config.toml next to binary)
      --list-devices          List all audio devices and exit
      --list-formats <device> List paired runtime/physical output formats
      --list-params <effect>  List all parameters for an AU effect and exit
      --monitor               Run the persistent native control app and levels UI
      --daemon                Event-driven mode: watch configured devices, auto start/stop
      --ui-preview            Open the editor without touching any audio device
      --doctor                Print the startup dependency report and exit
      --probe-input <device>  Capture 2 s from an input device, report the peak, exit
      --probe-system-audio    Materialize and capture 2 s from the native system-audio tap
      --verbose               Print detailed startup and runtime info
      --help, -h              Show this help message
    Effect names for --list-params:
      high_pass, low_pass, band_pass_filter, high_shelf_filter,
      low_shelf_filter, parametric_eq, nband_eq, graphic_eq, filter,
      multiband_compressor, dynamics_processor, delay, sample_delay,
      pitch, reverb, reverb2, sound_isolation, bass_mono, peak_limiter,
      auto_gain, true_multiband_compressor
    Signals:
      SIGHUP                  Reload config.toml without full restart
      SIGINT / SIGTERM        Graceful shutdown
    """)
}
// MARK: - Resolve config path
func resolveConfigPath(_ explicitPath: String?) -> String {
    if let path = explicitPath {
        return path
    }
    let binaryPath = CommandLine.arguments[0]
    let binaryDir = (binaryPath as NSString).deletingLastPathComponent
    let candidate = (binaryDir as NSString).appendingPathComponent("config.toml")
    if FileManager.default.fileExists(atPath: candidate) {
        return candidate
    }
    return "config.toml"
}

/// Signals the shell controller only after the complete graph, bridge prefill,
/// exact AUHAL client format, and physical-device transaction have succeeded.
/// A missing marker makes `ffx start` fail closed and restore direct output.
func markServiceReady() {
    guard let readyPath = ProcessInfo.processInfo.environment["AUDIOFX_READY_FILE"],
          !readyPath.isEmpty else { return }
    let payload = Data("\(ProcessInfo.processInfo.processIdentifier)\n".utf8)
    do {
        try payload.write(to: URL(fileURLWithPath: readyPath), options: .atomic)
    } catch {
        print("[audiofx] Warning: could not publish ready state: \(error.localizedDescription)")
    }
}
// MARK: - Signal Handling
nonisolated(unsafe) var activePipeline: AudioPipeline?
nonisolated(unsafe) var activeWatcher: DeviceWatcher?
nonisolated(unsafe) var activeApplicationController: AudioFXApplicationController?
nonisolated(unsafe) var activeBundledSession: AudioFXBundledAppSession?
nonisolated(unsafe) var activeBundledAppDelegate: AudioFXBundledAppDelegate?
nonisolated(unsafe) var signalSources: [DispatchSourceSignal] = []
// Signal handlers must be async-signal-safe, so shutdown work is routed
// through dispatch sources on the main queue (same pattern as SIGHUP below)
// instead of running teardown directly inside a signal(2) handler, where
// print/engine.stop can deadlock against the render and display threads.
func installSignalHandlers() {
    for sig in [SIGINT, SIGTERM] {
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        source.setEventHandler {
            if let controller = activeApplicationController {
                MainActor.assumeIsolated {
                    controller.shutdownFromSignal(sig)
                }
                return
            }
            print("\n[audiofx] Received signal \(sig), shutting down...")
            activeWatcher?.stop()
            activePipeline?.stop()
            AudioFXSystemAudioTapRegistry.stop()
            exit(0)
        }
        source.resume()
        signalSources.append(source)
    }

    // Re-running `ffx start` sends SIGUSR1 to reveal/activate the existing
    // persistent control window instead of spawning a second DSP process.
    signal(SIGUSR1, SIG_IGN)
    let showSource = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    showSource.setEventHandler {
        guard let controller = activeApplicationController else { return }
        MainActor.assumeIsolated {
            controller.showControlWindow()
        }
    }
    showSource.resume()
    signalSources.append(showSource)
}
// MARK: - Entry Point
// `ffx` redirects stdout to .audiofx.log, which makes it block-buffered: without
// this the startup and runtime lines only reach the file when the process exits
// or the 4 KB buffer fills, so a live run appears to log nothing.
setvbuf(stdout, nil, _IOLBF, 0)
let bundledLaunch = AudioFXResources.isBundledApp
let arguments = parseArguments(tolerateUnknown: bundledLaunch)
// Register custom AudioUnit subclasses with the AudioComponent registry before
// any AVAudioUnitEffect lookup (including --list-params) so they are discoverable.
BassMonoAudioUnit.register()
AutoGainAudioUnit.register()
TrueMultibandCompressorAudioUnit.register()
// --doctor
if arguments.doctor {
    exit(AudioFXStartupDoctor.run())
}
// --probe-system-audio
if arguments.probeSystemAudio {
    do {
        let tap = try AudioFXSystemAudioTap.create()
        let result = AudioFXInputProbe.run(
            deviceName: AudioFXSystemAudioTap.aggregateDeviceName
        )
        tap.stop()
        exit(result)
    } catch {
        var stderr = FileHandle.standardError
        print(
            "System-audio probe setup failed: \(error.localizedDescription)",
            to: &stderr
        )
        exit(1)
    }
}
// --probe-input <device>
if let probeDevice = arguments.probeInput {
    exit(AudioFXInputProbe.run(deviceName: probeDevice))
}
// --list-devices
if arguments.listDevices {
    let devices = DeviceManager.listDevices()
    if devices.isEmpty {
        print("No audio devices found.")
    } else {
        print("\("ID".padding(toLength: 6, withPad: " ", startingAt: 0))\("Name".padding(toLength: 35, withPad: " ", startingAt: 0))\("UID".padding(toLength: 45, withPad: " ", startingAt: 0))Sample Rate")
        print(String(repeating: "-", count: 100))
        for device in devices {
            let rate = DeviceManager.getDeviceSampleRate(device.id).map { String(format: "%.0f Hz", $0) } ?? "N/A"
            let idStr = "\(device.id)".padding(toLength: 6, withPad: " ", startingAt: 0)
            let nameStr = device.name.padding(toLength: 35, withPad: " ", startingAt: 0)
            let uidStr = device.uid.padding(toLength: 45, withPad: " ", startingAt: 0)
            print("\(idStr)\(nameStr)\(uidStr)\(rate)")
        }
    }
    exit(0)
}
if let formatDeviceName = arguments.listFormats {
    let normalizedFormatDeviceName = formatDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
    let matchingDevices = DeviceManager.listDevices().filter {
        $0.name.trimmingCharacters(in: .whitespacesAndNewlines).compare(
            normalizedFormatDeviceName,
            options: [.caseInsensitive, .diacriticInsensitive]
        ) == .orderedSame
    }
    guard matchingDevices.count == 1, let device = matchingDevices.first else {
        print("Expected one exact device named '\(formatDeviceName)'; found \(matchingDevices.count)")
        exit(1)
    }
    let capability: AudioOutputDeviceCapabilities
    do {
        capability = try DeviceManager.outputDeviceCapabilities(for: device.id)
    } catch {
        print("Cannot query paired formats for '\(formatDeviceName)': \(error.localizedDescription)")
        exit(1)
    }
    print("Paired runtime + physical formats for \(capability.device.name):")
    for rate in capability.formatSampleRateCandidates() {
        for depth in capability.selectablePhysicalBitDepths(at: rate) {
            if let selection = capability.outputFormatSelection(at: rate, bitDepth: depth) {
                print("  \(Int(rate)) Hz · \(depth)-bit \(selection.runtimeOutputFormat.encoding.displayName) · \(selection.runtimeOutputFormat.summary)")
            }
        }
    }
    for warning in capability.queryWarnings {
        print("  warning: \(warning)")
    }
    exit(0)
}
// --list-params <effect>
if let effectName = arguments.listParams {
    AudioPipeline.listParameters(effectName: effectName)
    exit(0)
}
// Bundled-app mode: a double-clicked `Audio Effects.app` receives no CLI
// arguments and no meaningful working directory, resolves its configuration
// from Application Support, and never exits on missing audio hardware — the
// session waits and attaches when devices appear.
if bundledLaunch, arguments.configPath == nil,
   !arguments.monitor, !arguments.daemon, !arguments.uiPreview {
    installSignalHandlers()
    signal(SIGHUP, SIG_IGN)
    let bundledSighupSource = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
    bundledSighupSource.setEventHandler {
        MainActor.assumeIsolated {
            activeBundledSession?.reloadFromDisk()
        }
    }
    bundledSighupSource.resume()
    signalSources.append(bundledSighupSource)
    let session = AudioFXBundledAppSession(verbose: arguments.verbose)
    activeBundledSession = session
    let bundledDelegate = AudioFXBundledAppDelegate()
    activeBundledAppDelegate = bundledDelegate
    bundledDelegate.install()
    NativeLevelsWindow.runApplicationEventLoop()
    exit(0)
}
// Normal daemon mode
let configPath = resolveConfigPath(arguments.configPath)
nonisolated(unsafe) var currentConfig: Config
do {
    let parsed = try TOMLParser.parse(contentsOf: configPath)
    currentConfig = AudioFXCaptureInput.normalizedConfig(parsed).config
} catch {
    var stderr = FileHandle.standardError
    print("Error loading config: \(error.localizedDescription)", to: &stderr)
    exit(1)
}
if arguments.verbose || arguments.monitor || arguments.daemon || arguments.uiPreview {
    print("[audiofx] Configuration loaded from: \(configPath)")
    print("[audiofx] Input:  \(currentConfig.device.inputDevice)")
    print("[audiofx] Output: \(currentConfig.device.outputDevice)")
    print("[audiofx] Sample rate: \(currentConfig.device.sampleRate)")
    print("[audiofx] Buffer request: \(currentConfig.device.bufferSize) frames")
    print("[audiofx] Preamp: \(currentConfig.preamp.gainDB) dB")
    print("[audiofx] EQ bands: \(currentConfig.eqBands.count)")
    print("[audiofx] Effects: \(currentConfig.effects.filter { $0.value.enabled }.map(\.key).sorted().joined(separator: ", "))")
}
if arguments.uiPreview {
    AudioFXUIPreview.run(
        config: currentConfig,
        configurationURL: URL(fileURLWithPath: configPath).standardizedFileURL
    )
}
do {
    currentConfig = try AudioFXSystemAudioTapRegistry.prepare(currentConfig)
} catch {
    var stderr = FileHandle.standardError
    print("Error preparing audio capture: \(error.localizedDescription)", to: &stderr)
    exit(1)
}
installSignalHandlers()
if !arguments.daemon {
    do {
        if arguments.monitor {
            let controller = AudioFXApplicationController(
                config: currentConfig,
                configurationURL: URL(fileURLWithPath: configPath).standardizedFileURL,
                verbose: arguments.verbose
            )
            activeApplicationController = controller
            try controller.start()
            markServiceReady()
        } else {
            let pipeline = AudioPipeline(config: currentConfig, verbose: arguments.verbose)
            activePipeline = pipeline
            try pipeline.start()
        }
    } catch {
        AudioFXSystemAudioTapRegistry.stop()
        var stderr = FileHandle.standardError
        print("Error starting audio pipeline: \(error.localizedDescription)", to: &stderr)
        exit(1)
    }
    if !arguments.monitor {
        print("[audiofx] Running — routing '\(currentConfig.device.inputDevice)' → '\(currentConfig.device.outputDevice)' @ \(currentConfig.device.sampleRate) Hz")
        print("[audiofx] Press Ctrl+C to stop | Send SIGHUP to reload config")
    }
}
// MARK: - SIGHUP config reload via DispatchSource
// Signal handlers must be async-signal-safe, so use a dispatch source instead
// of doing work directly in a signal(2) handler.
signal(SIGHUP, SIG_IGN)
let sighupSource = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
sighupSource.setEventHandler {
    print("\n[audiofx] Received SIGHUP, reloading config from: \(configPath)")
    if let controller = activeApplicationController {
        MainActor.assumeIsolated {
            controller.reloadFromDisk()
        }
        return
    }
    if arguments.daemon {
        do {
            // Parse first so a malformed edit leaves the working watcher and
            // route untouched. A new watcher owns the rebuilt pipeline.
            let parsed = try TOMLParser.parse(contentsOf: configPath)
            let newConfig = try AudioFXSystemAudioTapRegistry.prepare(parsed)
            activeWatcher?.stop()
            let newWatcher = DeviceWatcher(config: newConfig, verbose: arguments.verbose)
            activeWatcher = newWatcher
            currentConfig = newConfig
            newWatcher.start()
            AudioFXSystemAudioTapRegistry.stopIfUnused(by: newConfig)
            print("[audiofx] Daemon config reloaded successfully")
        } catch {
            var stderr = FileHandle.standardError
            print("[audiofx] Error reloading daemon config: \(error.localizedDescription)", to: &stderr)
        }
        return
    }

    var stoppedExistingPipeline = false
    // Re-parse config
    do {
        // Prepare a prospective native tap before stopping the known-good
        // route. A malformed config or failed prerequisite leaves playback
        // untouched.
        let parsed = try TOMLParser.parse(contentsOf: configPath)
        let newConfig = try AudioFXSystemAudioTapRegistry.prepare(parsed)
        activePipeline?.stop()
        activePipeline = nil
        stoppedExistingPipeline = true
        let newPipeline = AudioPipeline(config: newConfig, verbose: arguments.verbose, monitor: arguments.monitor)
        try newPipeline.start()
        activePipeline = newPipeline
        currentConfig = newConfig
        AudioFXSystemAudioTapRegistry.stopIfUnused(by: newConfig)
        print("[audiofx] Config reloaded successfully")
        if !arguments.monitor {
            print("[audiofx] Running — routing '\(newConfig.device.inputDevice)' → '\(newConfig.device.outputDevice)' @ \(newConfig.device.sampleRate) Hz")
        }
    } catch {
        var stderr = FileHandle.standardError
        print("[audiofx] Error reloading config: \(error.localizedDescription)", to: &stderr)
        guard stoppedExistingPipeline else {
            print("[audiofx] Previous config remains active")
            return
        }
        // Attempt to restart with previous config
        do {
            currentConfig = try AudioFXSystemAudioTapRegistry.prepare(currentConfig)
            let fallback = AudioPipeline(config: currentConfig, verbose: arguments.verbose, monitor: arguments.monitor)
            try fallback.start()
            activePipeline = fallback
            print("[audiofx] Reverted to previous config")
        } catch {
            AudioFXSystemAudioTapRegistry.stop()
            print("[audiofx] FATAL: Could not restart with previous config: \(error.localizedDescription)", to: &stderr)
            exit(1)
        }
    }
}
sighupSource.resume()
if arguments.daemon {
    let watcher = DeviceWatcher(config: currentConfig, verbose: arguments.verbose)
    activeWatcher = watcher
    watcher.start()
    print("[audiofx] Daemon mode — waiting for \(currentConfig.device.outputDevice) to appear")
    RunLoop.current.run()
} else if arguments.monitor {
    NativeLevelsWindow.runApplicationEventLoop()
} else {
    RunLoop.current.run()
}
