import Compression
import CoreGraphics
import Darwin
import Foundation
import ImageIO

/// Fuzzes project files along the chain the app runs when it opens and saves one:
/// `PaintProject.decode` → `CanvasDocument` → render → encode → `PaintProject.decode` → `CanvasDocument`.
///
/// Garbage JSON only makes Codable throw, so inputs start as valid projects (generated here,
/// or read from corpus folders) and are mutated as JSON trees: values that pass the schema
/// but are bad. Coordinates, transforms, rectangles and canvas sizes get non-finite tokens
/// (`NaN`, `1e999`, which JSON decoders must refuse) and huge or tiny finite values; erasers
/// reference missing strokes, strokes outside the eraser table, or carry references in places
/// decoding never resolves; the bottom layer gets `clipsToLayerBelow`; rasters get undecodable
/// or enormous PNGs; generic edits remove, duplicate and retype values. Some inputs also get
/// byte havoc on the document text, and preview PNGs with odd canvas size metadata.
///
/// Checks on a project that opens (decoding may refuse anything; that is the expected outcome):
/// - decoded values keep the decoder's limits and are finite (`decoded-*`);
/// - the render returns an image of the expected size (`render-*`);
/// - `clipsToLayerBelow` on the bottom layer changes nothing (`bottom-clip-changes-render`);
/// - the document encodes, the project reads back, the document decodes equal, encodes to the
///   same bytes and renders the same pixels (`encode-fails`, `reencoded-*`, `roundtrip-mismatch`,
///   `encoding-unstable`, `render-mismatch-after-roundtrip`);
/// - erasure references outside top-level strokes are reported, as decoding ignores them.
///
/// In-memory inputs (`--memory-chance`): NaN/±inf, which JSON cannot carry, put into fields
/// the decoder does not sanitize, then rendered and encoded. Encoding must throw, not crash.
/// Their reproducers are `NONFINITE\n` + JSON with "nan"/"+inf"/"-inf" strings.
///
/// A trap or sanitizer report kills the process; the signal handler first writes the input
/// under test to `--crash-file`. An input running over `--hang-seconds` is written there too,
/// and the process exits with 124. Run through `Tests/fuzz-project.sh`.

// MARK: - Crash and hang capture

/// Inputs are capped so the signal handler can copy from a preallocated buffer.
private let maximumInputBytes = 24 << 20
private let crashBuffer = UnsafeMutableRawPointer.allocate(byteCount: maximumInputBytes, alignment: 16)
private var crashCount = 0
private var crashPath: UnsafeMutablePointer<CChar>?
/// The step running now, printed when the process dies.
private var currentStage: StaticString = "idle"
/// Uptime when the current input started; 0 between inputs. Read by the watchdog thread.
private var inputStartedAt = 0.0
private let hangExitCode: Int32 = 124
private let nonfinitePrefix = Data("NONFINITE\n".utf8)

private func writeCurrentInput() {
    guard let crashPath else { return }
    let descriptor = open(crashPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
    if descriptor >= 0 {
        _ = write(descriptor, crashBuffer, crashCount)
        close(descriptor)
    }
}

private func printStage() {
    let prefix: StaticString = "project-fuzz: stopped during "
    let newline: StaticString = "\n"
    let stage = currentStage
    _ = write(STDERR_FILENO, prefix.utf8Start, prefix.utf8CodeUnitCount)
    _ = write(STDERR_FILENO, stage.utf8Start, stage.utf8CodeUnitCount)
    _ = write(STDERR_FILENO, newline.utf8Start, newline.utf8CodeUnitCount)
}

/// Writes the current input to `path` when the process dies from a trap, an abort
/// (sanitizer reports abort) or a memory fault, or when one input runs too long.
private func installCrashCapture(path: String, hangSeconds: Double) {
    _ = crashBuffer
    crashPath = strdup(path)
    for signalNumber in [SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS, SIGFPE] {
        signal(signalNumber) { received in
            printStage()
            writeCurrentInput()
            signal(received, SIG_DFL)
            raise(received)
        }
    }
    let watchdog = Thread {
        while true {
            sleep(1)
            let started = inputStartedAt
            guard started > 0, ProcessInfo.processInfo.systemUptime - started > hangSeconds else { continue }
            writeCurrentInput()
            printStage()
            FileHandle.standardError.write(Data("project-fuzz: one input ran over \(Int(hangSeconds)) s\n".utf8))
            _exit(hangExitCode)
        }
    }
    watchdog.start()
}

private func setCurrentInput(_ data: Data) {
    crashCount = 0
    let count = min(data.count, maximumInputBytes)
    data.withUnsafeBytes { bytes in
        if let base = bytes.baseAddress { crashBuffer.copyMemory(from: base, byteCount: count) }
    }
    crashCount = count
}

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("project-fuzz: \(message)\n".utf8))
    exit(2)
}

private func uptime() -> Double { ProcessInfo.processInfo.systemUptime }

/// Peak resident size of the process so far, in bytes (Darwin reports bytes).
private func peakResidentBytes() -> Int {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    return Int(usage.ru_maxrss)
}

// MARK: - Options

struct ProjectFuzzOptions {
    var iterations = Int.max
    var seconds = 180.0
    var seed = UInt64.random(in: 1...UInt64.max)
    var replay: [String] = []
    var findingsDirectory = ".agents/artifacts/fuzz/project/findings"
    var corpusDirectories: [String] = []
    var corpusMaxBytes = 2 << 20
    var crashFile = ".agents/artifacts/fuzz/project/crash-current"
    var slowMilliseconds = 3_000.0
    var hangSeconds = 60.0
    /// Renders stay under this many pixels per side unless the input is rendered at full scale.
    var maxRenderSide: CGFloat = 1_024
    var fullScaleChance = 0.03
    var scale: CGFloat?
    var memoryChance = 0.15
    var memoryBudgetMB = 512

    init(arguments: [String]) {
        var index = 0
        func value() -> String {
            index += 1
            guard index < arguments.count else { fail("missing value for \(arguments[index - 1])") }
            return arguments[index]
        }
        func positive(_ name: String) -> Double {
            guard let number = Double(value()), number > 0, number.isFinite else { fail("\(name) needs a positive number") }
            return number
        }
        func probability(_ name: String) -> Double {
            guard let number = Double(value()), number >= 0, number <= 1 else { fail("\(name) needs a number from 0 to 1") }
            return number
        }
        while index < arguments.count {
            let name = arguments[index]
            switch name {
            case "--iterations": iterations = Int(positive(name))
            case "--seconds": seconds = positive(name)
            case "--seed":
                guard let seed = UInt64(value()) else { fail("--seed needs an unsigned number") }
                self.seed = seed
            case "--findings": findingsDirectory = value()
            case "--corpus": corpusDirectories.append(value())
            case "--corpus-max-mb": corpusMaxBytes = Int(positive(name) * 1_048_576)
            case "--crash-file": crashFile = value()
            case "--slow-ms": slowMilliseconds = positive(name)
            case "--hang-seconds": hangSeconds = positive(name)
            case "--max-render-side": maxRenderSide = CGFloat(positive(name))
            case "--full-scale-chance": fullScaleChance = probability(name)
            case "--scale": scale = CGFloat(positive(name))
            case "--memory-chance": memoryChance = probability(name)
            case "--memory-budget-mb": memoryBudgetMB = Int(positive(name))
            case "--replay":
                replay = Array(arguments[(index + 1)...])
                index = arguments.count
                continue
            default:
                fail("unknown option \(name)")
            }
            index += 1
        }
    }
}

// MARK: - Random numbers

/// Deterministic for a given `--seed`, so a run can be repeated.
struct FuzzRandom: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Inputs and findings

struct FuzzInput {
    /// The document JSON, as embedded in the project.
    var document: Data
    var preview: Data
    var version = PaintProject.currentVersion
    /// How the input was made, for the finding's note.
    var notes: [String] = []
    var prefersFullScale = false

    /// The `.paintanytime` file.
    var projectData: Data {
        let envelope: [String: Any] = [
            "format": "Paint Anytime Project", "version": version,
            "document": document.base64EncodedString(), "preview": preview.base64EncodedString()
        ]
        return (try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys])) ?? Data()
    }
}

struct FuzzFinding {
    let signature: String
    let detail: String
    var reproducer = Data()
    var fileExtension = "paintanytime"
}

/// A value inside a mutable JSON tree, to read, replace or remove.
private struct JSONSlot {
    let dictionary: NSMutableDictionary?
    let array: NSMutableArray?
    let key: String
    let index: Int
    let path: String

    var value: Any { dictionary.map { $0[key] ?? NSNull() } ?? array![index] }

    func set(_ value: Any) {
        if let dictionary { dictionary[key] = value } else { array![index] = value }
    }
}

// MARK: - Fuzzer

final class ProjectFuzzer {
    /// Documents without a canvas size render on the watch screen they open on.
    static let fallbackCanvas = CGSize(width: 205, height: 251)
    /// Watch screens are 2× and so is export.
    static let appScale: CGFloat = 2

    let options: ProjectFuzzOptions
    var rng: FuzzRandom
    var corpus: [FuzzInput] = []
    var counts: [String: Int] = [:]
    var details: [String: String] = [:]
    private var lastDocument = Data()
    private var rawTokens: [String] = []
    private var stageTimes: [(name: String, seconds: Double)] = []

    private lazy var plainPreview: Data = Self.png(width: 4, height: 4, description: nil) ?? Data(Self.pngSignature)
    /// 16384² RGBA of zeros: about 1 MB of PNG that decodes to 1 GiB.
    private lazy var bombPNG: Data = Self.zeroPNG(width: 16_384, height: 16_384) ?? plainPreview
    /// Declares 10⁶ × 10⁶ pixels over a few bytes of image data.
    private lazy var declaredHugePNG: Data =
        Self.pngFile(width: 1_000_000, height: 1_000_000, idat: Self.zlibZeros(count: 4_096) ?? Data())

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
    private static let lenientEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(positiveInfinity: "+inf", negativeInfinity: "-inf", nan: "nan")
        return encoder
    }()
    private static let lenientDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(positiveInfinity: "+inf", negativeInfinity: "-inf", nan: "nan")
        return decoder
    }()

    init(options: ProjectFuzzOptions) {
        self.options = options
        rng = FuzzRandom(state: options.seed)
    }

    // MARK: Runs

    func run() -> Int32 {
        loadCorpus()
        try? FileManager.default.createDirectory(atPath: options.findingsDirectory, withIntermediateDirectories: true)
        let limit = options.iterations == .max ? "unlimited" : String(options.iterations)
        print("Project fuzz: seed \(options.seed), \(limit) inputs or \(Int(options.seconds)) s, corpus \(corpus.count) file(s)")
        let start = uptime()
        var done = 0
        while done < options.iterations, uptime() - start < options.seconds {
            var input = nextInput()
            if chance(0.85) { mutate(&input) }
            lastDocument = input.document
            let fullScale = input.prefersFullScale || chance(options.fullScaleChance)
            let injects = chance(options.memoryChance)
            for finding in test(projectData: input.projectData, fullScale: fullScale, injectsMemory: injects) {
                record(finding, notes: input.notes + (fullScale ? ["full scale"] : []))
            }
            done += 1
            if done % 500 == 0 { print("  \(done) inputs, \(counts.count) finding kind(s)") }
        }
        print("Done: \(done) inputs in \(Int(uptime() - start)) s, seed \(options.seed).")
        if counts.isEmpty {
            print("No findings.")
            return 0
        }
        print("Findings (first input of each kind in \(options.findingsDirectory)):")
        for signature in counts.keys.sorted() {
            print("  [\(signature)] ×\(counts[signature]!): \(details[signature]!)")
        }
        return 1
    }

    /// Checks saved inputs at full scale: projects, bare document JSON (as the watch gallery
    /// stores it) and in-memory reproducers (`NONFINITE\n` + JSON).
    func replay(_ paths: [String]) -> Int32 {
        var failed = false
        for path in paths {
            guard let data = FileManager.default.contents(atPath: path) else {
                print("\(path): cannot read")
                failed = true
                continue
            }
            let findings: [FuzzFinding]
            if data.starts(with: nonfinitePrefix) {
                guard let document = try? Self.lenientDecoder.decode(CanvasDocument.self,
                                                                     from: Data(data.dropFirst(nonfinitePrefix.count))) else {
                    print("\(path): not a readable in-memory document")
                    failed = true
                    continue
                }
                findings = measure(reproducer: data) { checkMemory(document, fullScale: true) }
            } else {
                let isProject = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["format"] != nil
                let project = isProject ? data : FuzzInput(document: data, preview: plainPreview).projectData
                findings = test(projectData: project, fullScale: true, injectsMemory: false)
            }
            if findings.isEmpty {
                print("\(path): ok")
            } else {
                failed = true
                for finding in findings { print("\(path): [\(finding.signature)] \(finding.detail)") }
            }
        }
        return failed ? 1 : 0
    }

    private func record(_ finding: FuzzFinding, notes: [String]) {
        counts[finding.signature, default: 0] += 1
        guard counts[finding.signature] == 1 else { return }
        details[finding.signature] = finding.detail
        let base = URL(fileURLWithPath: options.findingsDirectory).appendingPathComponent(finding.signature)
        let file = URL(fileURLWithPath: base.path + "." + finding.fileExtension)
        try? finding.reproducer.write(to: file)
        let text = """
            \(finding.detail)
            input: \(notes.joined(separator: "; "))
            seed \(options.seed)
            replay: Tests/fuzz-project.sh --replay \(file.path)

            """
        try? text.write(to: base.appendingPathExtension("txt"), atomically: true, encoding: .utf8)
        print("NEW [\(finding.signature)] \(finding.detail)\n    input: \(file.path)")
    }

    // MARK: Checks

    func test(projectData: Data, fullScale: Bool, injectsMemory: Bool) -> [FuzzFinding] {
        guard projectData.count <= maximumInputBytes else { return [] }
        return measure(reproducer: projectData) {
            let result = checkFile(projectData, fullScale: fullScale)
            var findings = result.findings
            for index in findings.indices where findings[index].reproducer.isEmpty {
                findings[index].reproducer = projectData
            }
            if injectsMemory, let document = result.document {
                findings += checkMemory(injectNonfinite(into: document), fullScale: fullScale)
            }
            return findings
        }
    }

    /// Runs one input under the watchdog and adds `slow` and `memory-peak` findings.
    private func measure(reproducer: Data, _ body: () -> [FuzzFinding]) -> [FuzzFinding] {
        setCurrentInput(reproducer)
        stageTimes = []
        let peakBefore = peakResidentBytes()
        let started = uptime()
        inputStartedAt = started
        var findings = body()
        inputStartedAt = 0
        currentStage = "idle"
        let stages = stageTimes.sorted { $0.seconds > $1.seconds }.prefix(3)
            .map { "\($0.name) \(Int($0.seconds * 1_000)) ms" }.joined(separator: ", ")
        let milliseconds = (uptime() - started) * 1_000
        if milliseconds > options.slowMilliseconds {
            findings.append(FuzzFinding(signature: "slow", detail: "\(Int(milliseconds)) ms for one input (\(stages))",
                                        reproducer: reproducer, fileExtension: Self.fileExtension(of: reproducer)))
        }
        let grown = peakResidentBytes() - peakBefore
        if grown > options.memoryBudgetMB << 20 {
            findings.append(FuzzFinding(signature: "memory-peak",
                                        detail: "peak resident size grew by \(grown >> 20) MB (\(stages))",
                                        reproducer: reproducer, fileExtension: Self.fileExtension(of: reproducer)))
        }
        return findings
    }

    @discardableResult
    private func stage<T>(_ name: StaticString, _ body: () throws -> T) rethrows -> T {
        currentStage = name
        let started = uptime()
        defer { stageTimes.append((name: "\(name)", seconds: uptime() - started)) }
        return try body()
    }

    /// The app's open → render → save → reopen chain for one project file.
    private func checkFile(_ data: Data, fullScale: Bool) -> (findings: [FuzzFinding], document: CanvasDocument?) {
        let project: PaintProject
        do {
            project = try stage("PaintProject.decode") { try PaintProject.decode(data) }
        } catch {
            return ([], nil) // Refusing a damaged file is the expected outcome.
        }
        let document: CanvasDocument
        do {
            document = try stage("CanvasDocument decode") { try JSONDecoder().decode(CanvasDocument.self, from: project.document) }
        } catch {
            return ([FuzzFinding(signature: "envelope-accepts-unreadable-document",
                                 detail: "PaintProject.decode accepts it, CanvasDocument does not: \(Self.describe(error))")], nil)
        }
        var findings = invariantFindings(document)
        findings += stage("erasureRefs scan") { ignoredErasureRefs(in: project.document) }

        let (size, scale) = renderTarget(for: document, fullScale: fullScale)
        let image = stage("render") { render(document, size: size, scale: scale) }
        findings += imageFindings(image, document: document, size: size, scale: scale)
        if let bottom = document.layers.first, bottom.clipsToLayerBelow {
            var unclipped = document
            unclipped.layers[0].clipsToLayerBelow = false
            let other = stage("render with the bottom layer unclipped") { render(unclipped, size: size, scale: scale) }
            if !Self.samePixels(image, other) {
                findings.append(FuzzFinding(signature: "bottom-clip-changes-render",
                                            detail: "clipsToLayerBelow on the bottom layer changes the image (\(Self.describe(size)) at \(scale)×)"))
            }
        }

        let encoded: Data
        do {
            encoded = try stage("encode") { try Self.encoder.encode(document) }
        } catch {
            findings.append(FuzzFinding(signature: "encode-fails", detail: "opens but cannot be saved: \(Self.describe(error))"))
            return (findings, document)
        }
        let file: Data
        do {
            file = try stage("PaintProject encode") {
                try JSONEncoder().encode(PaintProject(document: encoded, preview: project.preview, restoresCanvasSize: false))
            }
        } catch {
            findings.append(FuzzFinding(signature: "encode-fails", detail: "the project envelope cannot be written: \(Self.describe(error))"))
            return (findings, document)
        }
        let reopened: PaintProject
        do {
            reopened = try stage("PaintProject.decode of the saved file") { try PaintProject.decode(file) }
        } catch {
            findings.append(FuzzFinding(signature: "reencoded-project-rejected",
                                        detail: "the saved project does not open: \(Self.describe(error))"))
            return (findings, document)
        }
        let again: CanvasDocument
        do {
            again = try stage("CanvasDocument decode of the saved file") {
                try JSONDecoder().decode(CanvasDocument.self, from: reopened.document)
            }
        } catch {
            findings.append(FuzzFinding(signature: "reencoded-document-unreadable",
                                        detail: "the saved document does not decode: \(Self.describe(error))"))
            return (findings, document)
        }
        if again != document {
            findings.append(FuzzFinding(signature: "roundtrip-mismatch",
                                        detail: "save and reopen changes \(Self.difference(document, again))"))
        }
        if let second = try? stage("encode of the reopened document", { try Self.encoder.encode(again) }), second != encoded {
            findings.append(FuzzFinding(signature: "encoding-unstable",
                                        detail: "encoding the reopened document gives other bytes (\(encoded.count) → \(second.count))"))
        }
        let reopenedImage = stage("render of the reopened document") { render(again, size: size, scale: scale) }
        if !Self.samePixels(image, reopenedImage) {
            findings.append(FuzzFinding(signature: "render-mismatch-after-roundtrip",
                                        detail: "the reopened document renders differently (\(Self.describe(size)) at \(scale)×)"))
        }
        return (findings, document)
    }

    /// NaN and infinities in fields the decoder keeps as they are: rendering must not crash
    /// and encoding must throw.
    private func checkMemory(_ document: CanvasDocument, fullScale: Bool) -> [FuzzFinding] {
        guard let json = try? Self.lenientEncoder.encode(document) else { return [] }
        let reproducer = nonfinitePrefix + json
        guard reproducer.count <= maximumInputBytes else { return [] }
        setCurrentInput(reproducer)
        let (size, scale) = renderTarget(for: document, fullScale: fullScale)
        _ = stage("render of an in-memory non-finite document") { render(document, size: size, scale: scale) }
        let saved = stage("encode of an in-memory non-finite document") { try? JSONEncoder().encode(document) }
        guard saved != nil else { return [] }
        let path = Self.nonfinitePath(in: document) ?? "no non-finite value found"
        return [FuzzFinding(signature: "memory-encode-accepts-nonfinite",
                            detail: "JSONEncoder wrote a document with a non-finite value (\(path))",
                            reproducer: reproducer, fileExtension: "nonfinite.json")]
    }

    private func render(_ document: CanvasDocument, size: CGSize, scale: CGFloat) -> CGImage? {
        // As the exporter: the whole canvas with its frame.
        WatchBitmapRenderer.render(document: document, size: size, scale: scale, drawsFrame: true)
    }

    /// The app's 2× scale, reduced to `maxRenderSide` unless rendering at full scale.
    private func renderTarget(for document: CanvasDocument, fullScale: Bool) -> (CGSize, CGFloat) {
        let size = document.size(fallback: Self.fallbackCanvas)
        if let scale = options.scale { return (size, scale) }
        let side = max(size.width, size.height)
        guard !fullScale, side.isFinite, side * Self.appScale > options.maxRenderSide else { return (size, Self.appScale) }
        return (size, options.maxRenderSide / side)
    }

    private func invariantFindings(_ document: CanvasDocument) -> [FuzzFinding] {
        var problems: [String] = []
        if let size = document.canvasSize,
           !(size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0
             && size.width <= 2048 && size.height <= 2048) {
            problems.append("canvasSize \(Self.describe(size))")
        }
        if !(document.resolution.isFinite && document.resolution > 0) { problems.append("resolution \(document.resolution)") }
        if document.layers.isEmpty { problems.append("no layers") }
        if let frame = document.frame,
           !(frame.width > 0 && frame.width <= CanvasFrame.maximumWidth && frame.cornerRatio >= 0 && frame.cornerRatio <= 0.5
             && frame.cornerExponent >= 1 && frame.cornerExponent <= 8) {
            problems.append("frame \(frame)")
        }
        var findings: [FuzzFinding] = []
        if !problems.isEmpty {
            findings.append(FuzzFinding(signature: "decoded-invariant", detail: problems.joined(separator: "; ")))
        }
        if let path = Self.nonfinitePath(in: document) {
            findings.append(FuzzFinding(signature: "decoded-nonfinite", detail: "a non-finite value got through decoding at \(path)"))
        }
        return findings
    }

    private func imageFindings(_ image: CGImage?, document: CanvasDocument, size: CGSize, scale: CGFloat) -> [FuzzFinding] {
        let strokes = document.layers.reduce(0) { $0 + $1.strokes.count }
        let target = "\(Self.describe(size)) at \(scale)×, \(document.layers.count) layer(s), \(strokes) stroke(s)"
        guard let image else {
            if let path = Self.undecodableRasterPath(in: document) {
                return [FuzzFinding(signature: "render-nil-raster",
                                    detail: "render returned nil, so export and save fail; \(path) holds a PNG ImageIO cannot decode; \(target)")]
            }
            return [FuzzFinding(signature: "render-nil", detail: "render returned nil, so export and save fail; \(target)")]
        }
        let width = Int(ceil(size.width * scale)), height = Int(ceil(size.height * scale))
        guard image.width == width, image.height == height else {
            return [FuzzFinding(signature: "render-size",
                                detail: "image \(image.width)×\(image.height), expected \(width)×\(height); \(target)")]
        }
        return []
    }

    /// Decoding resolves `erasureRefs` only on top-level strokes. Anywhere else (an inline
    /// eraser, an eraser table entry) they decode without error and are never applied.
    private func ignoredErasureRefs(in document: Data) -> [FuzzFinding] {
        guard let root = try? JSONSerialization.jsonObject(with: document) else { return [] }
        let hasLayers = (root as? [String: Any])?["layers"].map { !($0 is NSNull) } ?? false
        let bulk: Set<String> = ["points", "fillRects", "excludedAreas", "raster", "style", "transform"]
        var found: String?
        func visit(_ value: Any, _ path: [String]) {
            guard found == nil else { return }
            if let dictionary = value as? [String: Any] {
                if dictionary["erasureRefs"] != nil {
                    let resolved = hasLayers ? path.count == 4 && path[0] == "layers" && path[2] == "strokes"
                        : path.count == 2 && path[0] == "strokes"
                    if !resolved {
                        found = path.joined(separator: ".")
                        return
                    }
                }
                for (key, child) in dictionary where !bulk.contains(key) { visit(child, path + [key]) }
            } else if let array = value as? [Any] {
                for (index, child) in array.enumerated() { visit(child, path + [String(index)]) }
            }
        }
        visit(root, [])
        guard let found else { return [] }
        return [FuzzFinding(signature: "ignored-erasure-ref",
                            detail: "erasureRefs at \(found) decode without error but are never applied")]
    }

    // MARK: In-memory non-finite values

    /// NaN or ±inf in one field the decoder keeps unchanged, so a replay of the reproducer
    /// rebuilds the same document.
    private func injectNonfinite(into original: CanvasDocument) -> CanvasDocument {
        var document = original
        if document.layers.allSatisfy({ $0.strokes.isEmpty }) { document.layers[0].strokes.append(randomStroke()) }
        let slots = document.layers.indices.flatMap { layer in document.layers[layer].strokes.indices.map { (layer, $0) } }
        let (layer, index) = pick(slots)
        var stroke = document.layers[layer].strokes[index]
        let float: Float = pick([.nan, .infinity, -.infinity])
        let double: CGFloat = pick([.nan, .infinity, -.infinity])
        if stroke.points.isEmpty { stroke.points = [PointerSample(position: .zero, pressure: 1, timestamp: 0)] }
        let point = int(0...(stroke.points.count - 1))
        switch int(0...9) {
        case 0:
            if chance(0.5) { stroke.points[point].position.x = float } else { stroke.points[point].position.y = float }
        case 1:
            stroke.points[point].pressure = float
        case 2:
            stroke.points[point].timestamp = Double(double)
        case 3:
            var transform = stroke.transform
            switch int(0...5) {
            case 0: transform.a = double
            case 1: transform.b = double
            case 2: transform.c = double
            case 3: transform.d = double
            case 4: transform.tx = double
            default: transform.ty = double
            }
            stroke.transform = transform
        case 4:
            var rect = SIMD4<Float>(10, 10, 60, 12)
            rect[int(0...3)] = float
            stroke.fillRects = (stroke.fillRects ?? []) + [rect]
        case 5:
            var bounds = stroke.raster?.bounds ?? CGRect(x: 10, y: 10, width: 20, height: 20)
            switch int(0...3) {
            case 0: bounds.origin.x = double
            case 1: bounds.origin.y = double
            case 2: bounds.size.width = double
            default: bounds.size.height = double
            }
            stroke.raster = StrokeRaster(png: stroke.raster?.png ?? plainPreview, bounds: bounds)
        case 6:
            stroke.excludedAreas.append([SIMD2(float, 0), SIMD2(10, 10), SIMD2(0, 10)])
        case 7:
            var style = stroke.style
            if chance(0.5) { style.width = float } else { style.color[int(0...3)] = float }
            stroke = Self.restyled(stroke, style)
        case 8:
            var eraser = randomStroke(.eraser)
            eraser.points[0].position.x = float
            stroke.erasures.append(eraser)
        default:
            if chance(0.5) {
                document.layers[layer].opacity = float
            } else {
                document.backgroundColor[int(0...3)] = float
            }
        }
        document.layers[layer].strokes[index] = stroke
        return document
    }

    /// `style` is immutable on a stroke: the same stroke with another style.
    private static func restyled(_ stroke: Stroke, _ style: PencilStyle) -> Stroke {
        var copy = Stroke(points: stroke.points, style: style, id: stroke.id)
        copy.locksTransparency = stroke.locksTransparency
        copy.transform = stroke.transform
        copy.raster = stroke.raster
        copy.excludedAreas = stroke.excludedAreas
        copy.erasures = stroke.erasures
        copy.fillRects = stroke.fillRects
        return copy
    }

    // MARK: Document inspection

    private static func finite(_ value: SIMD2<Float>) -> Bool { value.x.isFinite && value.y.isFinite }
    private static func finite(_ value: SIMD4<Float>) -> Bool {
        value.x.isFinite && value.y.isFinite && value.z.isFinite && value.w.isFinite
    }

    private static func nonfinitePath(in document: CanvasDocument) -> String? {
        if let size = document.canvasSize, !(size.width.isFinite && size.height.isFinite) { return "canvasSize" }
        if !document.resolution.isFinite { return "resolution" }
        if !finite(document.backgroundColor) { return "backgroundColor" }
        if let frame = document.frame,
           !(frame.width.isFinite && frame.cornerRatio.isFinite && frame.cornerExponent.isFinite && finite(frame.color)) {
            return "frame"
        }
        if let duration = document.metadata?.activeDuration, !duration.isFinite { return "metadata.activeDuration" }
        for (layerIndex, layer) in document.layers.enumerated() {
            if !layer.opacity.isFinite { return "layers[\(layerIndex)].opacity" }
            for (strokeIndex, stroke) in layer.strokes.enumerated() {
                if let path = nonfinitePath(in: stroke) { return "layers[\(layerIndex)].strokes[\(strokeIndex)].\(path)" }
            }
        }
        return nil
    }

    private static func nonfinitePath(in stroke: Stroke) -> String? {
        if let index = stroke.points.firstIndex(where: { !(finite($0.position) && $0.pressure.isFinite && $0.timestamp.isFinite) }) {
            return "points[\(index)]"
        }
        let style = stroke.style
        if !(finite(style.color) && style.width.isFinite && style.opacity.isFinite && style.blurStrength.isFinite
             && style.blurRadius.isFinite && style.fillSensitivity.isFinite && style.reedAngle.isFinite) {
            return "style"
        }
        let t = stroke.transform
        if ![t.a, t.b, t.c, t.d, t.tx, t.ty].allSatisfy({ $0.isFinite }) { return "transform" }
        if let bounds = stroke.raster?.bounds,
           ![bounds.origin.x, bounds.origin.y, bounds.size.width, bounds.size.height].allSatisfy({ $0.isFinite }) {
            return "raster.bounds"
        }
        if let index = stroke.excludedAreas.firstIndex(where: { !$0.allSatisfy { finite($0) } }) { return "excludedAreas[\(index)]" }
        if let index = stroke.fillRects?.firstIndex(where: { !finite($0) }) { return "fillRects[\(index)]" }
        for (index, eraser) in stroke.erasures.enumerated() {
            if let path = nonfinitePath(in: eraser) { return "erasures[\(index)].\(path)" }
        }
        return nil
    }

    private static func undecodableRasterPath(in document: CanvasDocument) -> String? {
        func search(_ stroke: Stroke, _ path: String) -> String? {
            if let raster = stroke.raster {
                let image = CGImageSourceCreateWithData(raster.png as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
                if image == nil { return path + ".raster" }
            }
            for (index, eraser) in stroke.erasures.enumerated() {
                if let found = search(eraser, path + ".erasures[\(index)]") { return found }
            }
            return nil
        }
        for (layerIndex, layer) in document.layers.enumerated() {
            for (strokeIndex, stroke) in layer.strokes.enumerated() {
                if let found = search(stroke, "layers[\(layerIndex)].strokes[\(strokeIndex)]") { return found }
            }
        }
        return nil
    }

    /// The first field that differs, for `roundtrip-mismatch`.
    private static func difference(_ a: CanvasDocument, _ b: CanvasDocument) -> String {
        if a.id != b.id { return "id" }
        if a.canvasSize != b.canvasSize {
            return "canvasSize \(a.canvasSize.map(describe) ?? "nil") → \(b.canvasSize.map(describe) ?? "nil")"
        }
        if a.resolution != b.resolution { return "resolution \(a.resolution) → \(b.resolution)" }
        if a.backgroundColor != b.backgroundColor || a.backgroundIsVisible != b.backgroundIsVisible { return "background" }
        if a.frame != b.frame { return "frame" }
        if a.metadata != b.metadata { return "metadata" }
        if a.layers.count != b.layers.count { return "layer count \(a.layers.count) → \(b.layers.count)" }
        for (layerIndex, (x, y)) in zip(a.layers, b.layers).enumerated() {
            if x.id != y.id || x.name != y.name || x.isVisible != y.isVisible || x.opacity != y.opacity
                || x.locksTransparency != y.locksTransparency || x.clipsToLayerBelow != y.clipsToLayerBelow {
                return "layers[\(layerIndex)] properties"
            }
            if x.strokes.count != y.strokes.count { return "layers[\(layerIndex)] stroke count \(x.strokes.count) → \(y.strokes.count)" }
            for (strokeIndex, (p, q)) in zip(x.strokes, y.strokes).enumerated() where p != q {
                return "layers[\(layerIndex)].strokes[\(strokeIndex)].\(strokeDifference(p, q))"
            }
        }
        return "a field the comparison does not name"
    }

    private static func strokeDifference(_ a: Stroke, _ b: Stroke) -> String {
        if a.id != b.id { return "id" }
        if a.points != b.points { return "points" }
        if a.style != b.style { return "style" }
        if a.locksTransparency != b.locksTransparency { return "locksTransparency" }
        if a.transform != b.transform { return "transform" }
        if a.raster != b.raster { return "raster" }
        if a.excludedAreas != b.excludedAreas { return "excludedAreas" }
        if a.fillRects != b.fillRects { return "fillRects" }
        if a.erasures.count != b.erasures.count { return "erasures count \(a.erasures.count) → \(b.erasures.count)" }
        for (index, (x, y)) in zip(a.erasures, b.erasures).enumerated() where x != y {
            return "erasures[\(index)].\(strokeDifference(x, y))"
        }
        return "a field the comparison does not name"
    }

    private static func samePixels(_ a: CGImage?, _ b: CGImage?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        guard a.width == b.width, a.height == b.height, a.bytesPerRow == b.bytesPerRow, a.bitmapInfo == b.bitmapInfo,
              let left = a.dataProvider?.data, let right = b.dataProvider?.data else { return false }
        return (left as Data) == (right as Data)
    }

    private static func describe(_ size: CGSize) -> String { "\(size.width)×\(size.height)" }
    private static func describe(_ error: Error) -> String { String(String(describing: error).prefix(300)) }
    private static func fileExtension(of reproducer: Data) -> String {
        reproducer.starts(with: nonfinitePrefix) ? "nonfinite.json" : "paintanytime"
    }

    // MARK: Random helpers

    private func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &rng) }
    private func float(_ range: ClosedRange<Float>) -> Float { Float.random(in: range, using: &rng) }
    private func chance(_ probability: Double) -> Bool { Double.random(in: 0..<1, using: &rng) < probability }
    private func byte() -> UInt8 { UInt8.random(in: 0...255, using: &rng) }
    private func pick<T>(_ values: [T]) -> T { values[int(0...(values.count - 1))] }

    // MARK: Seeds

    private func loadCorpus() {
        for folder in options.corpusDirectories {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else { continue }
            for name in names.sorted() {
                let lowercased = name.lowercased()
                guard lowercased.hasSuffix(".paintanytime") || lowercased.hasSuffix(".json") else { continue }
                let path = (folder as NSString).appendingPathComponent(name)
                let attributes = try? FileManager.default.attributesOfItem(atPath: path)
                guard let size = attributes?[.size] as? Int, size <= min(options.corpusMaxBytes, maximumInputBytes / 2),
                      let data = FileManager.default.contents(atPath: path) else { continue }
                if let project = try? JSONDecoder().decode(PaintProject.self, from: data) {
                    corpus.append(FuzzInput(document: project.document, preview: project.preview, version: project.version,
                                            notes: ["corpus \(name)"]))
                } else if lowercased.hasSuffix(".json"), !data.starts(with: nonfinitePrefix) {
                    // A watch gallery document stored next to its PNG.
                    corpus.append(FuzzInput(document: data, preview: plainPreview, notes: ["corpus \(name)"]))
                }
            }
        }
    }

    private func nextInput() -> FuzzInput {
        if !corpus.isEmpty, chance(0.15) { return pick(corpus) }
        return generatedInput()
    }

    /// A random valid project: layers with every instrument, clipping, shared and inline
    /// erasers, rasters, transforms, cutouts, a frame and metadata.
    private func generatedInput() -> FuzzInput {
        var document = CanvasDocument()
        let layerCount = int(1...4)
        document.layers = (0..<layerCount).map { index in
            CanvasLayer(name: "Layer \(index + 1)", strokes: (0..<int(0...6)).map { _ in randomStroke() },
                        isVisible: chance(0.9), opacity: pick([1, 1, 0.5, 0] as [Float]), locksTransparency: chance(0.1),
                        clipsToLayerBelow: index > 0 && chance(0.25))
        }
        // Lasso attaches copies of one eraser to several strokes; the encoder stores it once.
        if chance(0.3) {
            let eraser = randomStroke(.eraser)
            for _ in 0..<int(1...3) {
                let layer = int(0...(layerCount - 1))
                guard !document.layers[layer].strokes.isEmpty else { continue }
                let index = int(0...(document.layers[layer].strokes.count - 1))
                var copy = eraser
                if chance(0.5) {
                    copy.transform = StrokeTransform(CGAffineTransform(translationX: CGFloat(float(-20...20)),
                                                                       y: CGFloat(float(-20...20))))
                }
                document.layers[layer].strokes[index].erasures.append(copy)
            }
        }
        let sizeRoll = int(0...9)
        let canvas: CGSize? = sizeRoll < 2 ? nil
            : sizeRoll < 8 ? CGSize(width: int(16...300), height: int(16...300))
            : pick([CGSize(width: 1_024, height: 1_024), CGSize(width: 2_048, height: 1_536),
                    CGSize(width: 2_048, height: 2_048), CGSize(width: 1, height: 2_048)])
        document.canvasSize = canvas
        document.resolution = pick([72, 144, 326])
        document.backgroundColor = SIMD4(float(0...1), float(0...1), float(0...1), 1)
        document.backgroundIsVisible = chance(0.8)
        if chance(0.2) { document.frame = CanvasFrame(width: float(1...30), cornerRatio: float(0...0.5)) }
        if chance(0.3) {
            var metadata = ProjectMetadata()
            metadata.title = "Fuzz"
            metadata.createdAt = Date(timeIntervalSince1970: Double(int(0...2_000_000_000)))
            metadata.activeDuration = Double(int(0...10_000))
            document.metadata = metadata
        }
        let documentData = (try? JSONEncoder().encode(document)) ?? Data("{}".utf8)
        // Legacy files have no canvas size; the preview's PNG metadata restores it.
        let restored: CGSize? = canvas == nil && chance(0.7) ? CGSize(width: int(16...400), height: int(16...400)) : canvas
        let description = restored.map { "{\"canvasWidthPoints\":\($0.width),\"canvasHeightPoints\":\($0.height)}" }
        let preview = Self.png(width: 4, height: 4, description: description) ?? plainPreview
        return FuzzInput(document: documentData, preview: preview,
                         notes: ["generated: \(layerCount) layer(s), canvas \(canvas.map(Self.describe) ?? "none")"])
    }

    private func randomStroke(_ instrument: DrawingInstrument? = nil) -> Stroke {
        let instrument = instrument ?? pick(DrawingInstrument.allCases)
        var style = PencilStyle.initial(for: instrument)
        style.color = SIMD4(float(0...1), float(0...1), float(0...1), pick([1, 1, 0.5, 0] as [Float]))
        style.width = pick([1, 2, 4, 8, 16, 40, 80] as [Float])
        style.opacity = pick([1, 1, 0.6, 0.1] as [Float])
        style.blendingMode = pick(ColorBlendingMode.allCases)
        style.eraserMode = instrument == .eraser && chance(0.8) ? .pixels : pick(EraserMode.allCases)
        style.smoothFill = chance(0.5)
        style.reedAngle = float(-90...90)
        var position = SIMD2<Float>(float(-20...220), float(-20...270))
        let points = (0..<int(1...24)).map { index -> PointerSample in
            position += SIMD2(float(-12...12), float(-12...12))
            return PointerSample(position: position, pressure: float(0.05...1), timestamp: Double(index) / 60)
        }
        var stroke = Stroke(points: points, style: style)
        if instrument == .fill {
            stroke.fillRects = (0..<int(1...4)).map { _ in
                let x = float(0...150), y = float(0...200)
                return SIMD4(x, y, x + float(1...60), y + float(1...4))
            }
        }
        if chance(0.2) {
            stroke.transform = StrokeTransform(CGAffineTransform(a: CGFloat(float(0.2...2)), b: CGFloat(float(-0.5...0.5)),
                                                                 c: CGFloat(float(-0.5...0.5)), d: CGFloat(float(0.2...2)),
                                                                 tx: CGFloat(float(-40...40)), ty: CGFloat(float(-40...40))))
        }
        if chance(0.08) {
            let png = Self.png(width: int(1...12), height: int(1...12), description: nil) ?? plainPreview
            stroke.raster = StrokeRaster(png: png, bounds: CGRect(x: CGFloat(float(0...150)), y: CGFloat(float(0...200)),
                                                                  width: CGFloat(float(1...60)), height: CGFloat(float(1...60))))
        }
        if chance(0.1) {
            stroke.excludedAreas = [(0..<int(3...6)).map { _ in SIMD2(float(0...200), float(0...250)) }]
        }
        return stroke
    }

    // MARK: Mutation

    private func mutate(_ input: inout FuzzInput) {
        rawTokens = []
        if chance(0.1) {
            input.preview = weirdPreview()
            input.notes.append("odd preview")
        }
        if chance(0.04) {
            input.version = pick([0, 1, 3, -1, Int(Int32.max)])
            input.notes.append("version \(input.version)")
        }
        if chance(0.1) {
            for _ in 0..<int(1...4) { havoc(&input.document) }
            input.notes.append("text havoc")
            return
        }
        guard let root = try? JSONSerialization.jsonObject(with: input.document, options: [.mutableContainers]),
              root is NSMutableDictionary else {
            havoc(&input.document)
            input.notes.append("text havoc")
            return
        }
        for _ in 0..<int(1...3) {
            let note: String
            switch int(0...10) {
            case 0, 1: note = mutateCoordinate(root)
            case 2: note = mutateCanvas(root, input: &input)
            case 3, 4: note = mutateErasers(root)
            case 5: note = mutateClipping(root)
            case 6: note = mutateStyle(root)
            case 7: note = mutateBulk(root)
            case 8: note = mutateRaster(root)
            default: note = mutateGeneric(root)
            }
            input.notes.append(note)
        }
        guard JSONSerialization.isValidJSONObject(root),
              let data = try? JSONSerialization.data(withJSONObject: root) else { return }
        input.document = substituteRawTokens(data)
    }

    /// JSONSerialization cannot write NaN or out-of-range numbers: a placeholder string goes
    /// into the tree and becomes the raw token after serialization.
    private func raw(_ token: String) -> String {
        rawTokens.append(token)
        return "@@RAW\(rawTokens.count - 1)@@"
    }

    private func substituteRawTokens(_ data: Data) -> Data {
        guard !rawTokens.isEmpty else { return data }
        var text = String(decoding: data, as: UTF8.self)
        for (index, token) in rawTokens.enumerated() {
            text = text.replacingOccurrences(of: "\"@@RAW\(index)@@\"", with: token)
        }
        return Data(text.utf8)
    }

    private func describeValue(_ value: Any) -> String {
        if let text = value as? String, text.hasPrefix("@@RAW"), let index = Int(text.dropFirst(5).dropLast(2)),
           rawTokens.indices.contains(index) {
            return rawTokens[index]
        }
        if let array = value as? NSArray { return "[" + array.map { describeValue($0) }.joined(separator: ", ") + "]" }
        return String(String(describing: value).prefix(80))
    }

    /// A number the schema accepts or a raw token it should refuse.
    private func extremeNumber() -> Any {
        if chance(0.45) {
            return raw(pick(["NaN", "Infinity", "-Infinity", "1e999", "-1e999", "1e39", "-1e39", "3.4028236e38",
                             "1e309", "-1e309", "-0.0", "4e-324", "1E400", "1e-46"]))
        }
        return NSNumber(value: pick([0, -0.0, 1, -1, 0.5, 1e-300, 4.9e-324, 1e-45, 3.4028234663852886e38,
                                     -3.4028234663852886e38, 1.7976931348623157e308, -1.7976931348623157e308,
                                     1e300, -1e300, 1e18, 9.3e18, -9.3e18, 4_294_967_296, 2_147_483_648, 1e9, -1e9,
                                     65_536, 8_193, 4_097, 2_048.0001, 2_048, 1_024] as [Double]))
    }

    /// Point positions, pressures, transforms, raster bounds, fill rectangles, cutouts, canvas size.
    private func mutateCoordinate(_ root: Any) -> String {
        let markers = [".points.", ".transform", ".bounds", ".fillRects", ".excludedAreas", ".canvasSize", ".erasers."]
        let numbers = Self.slots(in: root).filter { slot in
            Self.isNumber(slot.value) && markers.contains { slot.path.contains($0) }
        }
        guard !numbers.isEmpty else { return mutateGeneric(root) }
        let slot = pick(numbers)
        let value = extremeNumber()
        slot.set(value)
        // Both coordinates of a point, or a whole rectangle, often go bad together.
        if chance(0.3), let array = slot.array {
            for index in 0..<array.count where Self.isNumber(array[index]) { array[index] = value }
        }
        return "\(slot.path) = \(describeValue(value))"
    }

    private func mutateCanvas(_ root: Any, input: inout FuzzInput) -> String {
        guard let document = root as? NSMutableDictionary else { return mutateGeneric(root) }
        switch int(0...4) {
        case 0, 1:
            let sizes: [Any] = [
                Self.array([1e9, 1e9]), Self.array([2_048, 2_048]), Self.array([2_048, 1]), Self.array([1, 2_048]),
                Self.array([2_048.0001, 100]), Self.array([1e-300, 1e-300]), Self.array([4.9e-324, 1]),
                Self.array([1e-7, 1e-7]), Self.array([0, 100]), Self.array([-5, 100]), Self.array([4_096, 4_096]),
                Self.array([1.7976931348623157e308, 1.7976931348623157e308]), Self.array([100]),
                Self.array([100, 100, 100]), "2048", NSNull(), NSMutableDictionary(dictionary: ["width": 100, "height": 100]),
                Self.array([extremeNumber(), extremeNumber()])
            ]
            let value = pick(sizes)
            document["canvasSize"] = value
            // Large canvases matter at the app's own scale.
            input.prefersFullScale = input.prefersFullScale || chance(0.3)
            return "canvasSize = \(describeValue(value))"
        case 2:
            let value = extremeNumber()
            document["resolution"] = value
            return "resolution = \(describeValue(value))"
        case 3:
            // Legacy file: the size comes from the preview's PNG metadata.
            document.removeObject(forKey: "canvasSize")
            input.preview = weirdPreview()
            return "canvasSize from odd preview metadata"
        default:
            document["frame"] = NSMutableDictionary(dictionary: [
                "width": extremeNumber(), "cornerRatio": extremeNumber(), "cornerExponent": extremeNumber(),
                "color": Self.array([extremeNumber(), 0, 0, 1])
            ])
            return "frame with extreme values"
        }
    }

    /// References to missing or wrong erasers, references decoding never resolves,
    /// duplicate table IDs, extreme placements and many placements of one eraser.
    private func mutateErasers(_ root: Any) -> String {
        guard let document = root as? NSMutableDictionary else { return mutateGeneric(root) }
        let strokes = Self.layerStrokes(document)
        guard !strokes.isEmpty else { return mutateGeneric(root) }
        let target = pick(strokes)
        let tableEntries = (document["erasers"] as? NSMutableArray).map(Self.dictionaries) ?? []
        let tableIDs = tableEntries.compactMap { $0["id"] as? String }
        let strokeIDs = strokes.compactMap { $0["id"] as? String }
        func references(of stroke: NSMutableDictionary) -> NSMutableArray {
            if let existing = stroke["erasureRefs"] as? NSMutableArray { return existing }
            let created = NSMutableArray()
            stroke["erasureRefs"] = created
            return created
        }
        switch int(0...8) {
        case 0:
            references(of: target).add(Self.reference(UUID().uuidString))
            return "erasureRef to a missing eraser"
        case 1:
            guard !strokeIDs.isEmpty else { return mutateGeneric(root) }
            references(of: target).add(Self.reference(pick(strokeIDs)))
            return "erasureRef to a stroke outside the eraser table"
        case 2:
            guard let table = document["erasers"] as? NSMutableArray, table.count > 0 else {
                references(of: target).add(Self.reference(UUID().uuidString))
                return "erasureRef to a missing eraser"
            }
            if chance(0.5) {
                document.removeObject(forKey: "erasers")
                return "eraser table removed"
            }
            table.removeObject(at: int(0...(table.count - 1)))
            return "eraser table entry removed"
        case 3:
            // References on an inline eraser or a table entry: decoding never resolves them.
            let host: NSMutableDictionary
            if !tableEntries.isEmpty, chance(0.5) {
                host = pick(tableEntries)
            } else {
                let inline = (target["erasures"] as? NSMutableArray) ?? NSMutableArray()
                target["erasures"] = inline
                if inline.count == 0 { inline.add(jsonEraser()) }
                let erasers = Self.dictionaries(inline)
                guard !erasers.isEmpty else { return mutateGeneric(root) }
                host = pick(erasers)
            }
            let id = !tableIDs.isEmpty && chance(0.5) ? pick(tableIDs) : UUID().uuidString
            references(of: host).add(Self.reference(id))
            return "nested erasureRef"
        case 4:
            // Two table entries with one ID: decoding keeps the first.
            guard let table = document["erasers"] as? NSMutableArray, !tableEntries.isEmpty,
                  let copy = Self.deepCopy(pick(tableEntries)) as? NSMutableDictionary else { return mutateGeneric(root) }
            if let points = copy["points"] as? NSMutableArray, points.count > 1 { points.removeObject(at: 0) }
            table.add(copy)
            return "duplicate eraser table id"
        case 5:
            let reference = Self.reference(tableIDs.isEmpty ? Self.addTableEntry(jsonEraser(), to: document) : pick(tableIDs))
            (reference["transform"] as? NSMutableDictionary)?[pick(["a", "b", "c", "d", "tx", "ty"])] = extremeNumber()
            references(of: target).add(reference)
            return "erasureRef with an extreme transform"
        case 6:
            let id = tableIDs.isEmpty ? Self.addTableEntry(jsonEraser(), to: document) : pick(tableIDs)
            let list = references(of: target)
            let count = pick([100, 1_000, 3_000])
            let reference = Self.reference(id)
            for _ in 0..<count { list.add(reference) }
            return "\(count) erasureRefs to one eraser"
        case 7:
            // A regular stroke used as an eraser.
            guard let copy = Self.deepCopy(pick(strokes)) as? NSMutableDictionary else { return mutateGeneric(root) }
            copy["id"] = UUID().uuidString
            copy.removeObject(forKey: "erasureRefs")
            references(of: target).add(Self.reference(Self.addTableEntry(copy, to: document)))
            return "non-eraser stroke in the eraser table"
        default:
            // An eraser with its stroke's ID that references itself.
            let id = (target["id"] as? String) ?? UUID().uuidString
            let eraser = jsonEraser()
            eraser["id"] = id
            references(of: eraser).add(Self.reference(id))
            _ = Self.addTableEntry(eraser, to: document)
            references(of: target).add(Self.reference(id))
            return "eraser with its stroke's id, referencing itself"
        }
    }

    private func mutateClipping(_ root: Any) -> String {
        guard let document = root as? NSMutableDictionary, let layers = document["layers"] as? NSMutableArray,
              let bottom = Self.dictionaries(layers).first else { return mutateGeneric(root) }
        switch int(0...4) {
        case 0:
            bottom["clipsToLayerBelow"] = true
            return "bottom layer clipped"
        case 1:
            for layer in Self.dictionaries(layers) { layer["clipsToLayerBelow"] = true }
            return "every layer clipped"
        case 2:
            bottom["clipsToLayerBelow"] = true
            if chance(0.5) { bottom["isVisible"] = false } else { bottom["opacity"] = 0 }
            return "bottom layer clipped and hidden"
        case 3:
            // A clipping group over a hidden base; a single layer gets a clipped copy above it.
            if layers.count == 1, let copy = Self.deepCopy(bottom) as? NSMutableDictionary {
                copy["id"] = UUID().uuidString
                layers.add(copy)
            }
            let all = Self.dictionaries(layers)
            guard all.count > 1 else { return mutateGeneric(root) }
            let index = int(1...(all.count - 1))
            all[index]["clipsToLayerBelow"] = true
            all[index - 1]["isVisible"] = chance(0.5)
            all[index - 1]["clipsToLayerBelow"] = chance(0.3)
            return "clipping group over layer \(index - 1)"
        default:
            let value = pick([1, "true", NSNull(), 0] as [Any])
            bottom["clipsToLayerBelow"] = value
            return "bottom clipsToLayerBelow = \(describeValue(value))"
        }
    }

    private func mutateStyle(_ root: Any) -> String {
        guard let document = root as? NSMutableDictionary else { return mutateGeneric(root) }
        if chance(0.25), let layers = document["layers"] as? NSMutableArray {
            let list = Self.dictionaries(layers)
            if !list.isEmpty {
                let value = extremeNumber()
                pick(list)["opacity"] = value
                return "layer opacity = \(describeValue(value))"
            }
        }
        let styles = Self.allStrokes(document).compactMap { $0["style"] as? NSMutableDictionary }
        guard !styles.isEmpty else { return mutateGeneric(root) }
        let style = pick(styles)
        let field = pick(["width", "width", "opacity", "blurStrength", "blurRadius", "fillSensitivity", "reedAngle",
                          "color", "instrument", "eraserMode", "blendingMode"])
        let value: Any
        switch field {
        case "color": value = Self.array((0..<4).map { _ in chance(0.5) ? extremeNumber() : NSNumber(value: float(0...1)) as Any })
        case "instrument": value = pick([99, -1, 11, 8, 9, 10, 2.5] as [Any])
        case "eraserMode": value = pick([2, -1, 1] as [Any])
        case "blendingMode": value = pick(["", "zzz", "Normal", 3] as [Any])
        default: value = extremeNumber()
        }
        style[field] = value
        return "style.\(field) = \(describeValue(value))"
    }

    private func mutateBulk(_ root: Any) -> String {
        guard let document = root as? NSMutableDictionary else { return mutateGeneric(root) }
        let strokes = Self.layerStrokes(document)
        let layers = document["layers"] as? NSMutableArray
        switch int(0...4) {
        case 0:
            guard !strokes.isEmpty, let points = pick(strokes)["points"] as? NSMutableArray, points.count > 0 else {
                return mutateGeneric(root)
            }
            let original = points.count
            for index in 0..<pick([500, 2_000, 5_000]) { points.add(points[index % original]) }
            return "stroke with \(points.count) points"
        case 1:
            // One stroke ID twice in a layer.
            let lists = layers.map(Self.dictionaries)?.compactMap { $0["strokes"] as? NSMutableArray }.filter { $0.count > 0 } ?? []
            guard !lists.isEmpty else { return mutateGeneric(root) }
            let list = pick(lists)
            list.add(Self.deepCopy(list[int(0...(list.count - 1))]))
            return "duplicate stroke id"
        case 2:
            guard let layers, layers.count > 0 else { return mutateGeneric(root) }
            let count = pick([2, 16, 64])
            let newIDs = chance(0.5)
            for _ in 0..<count {
                let copy = Self.deepCopy(layers[0])
                if newIDs, let layer = copy as? NSMutableDictionary { layer["id"] = UUID().uuidString }
                layers.add(copy)
            }
            return "\(count) copies of the bottom layer\(newIDs ? "" : " with its id")"
        case 3:
            guard !strokes.isEmpty else { return mutateGeneric(root) }
            let polygon: NSMutableArray
            switch int(0...2) {
            case 0: polygon = Self.array([Self.array([0, 0])])
            case 1: polygon = Self.array((0..<2_000).map { _ in Self.array([NSNumber(value: float(-50...300)), NSNumber(value: float(-50...300))]) })
            default: polygon = Self.array((0..<3).map { _ in Self.array([extremeNumber(), extremeNumber()]) })
            }
            pick(strokes)["excludedAreas"] = Self.array([polygon])
            return "excludedAreas polygon of \(polygon.count) point(s)"
        default:
            if let layers, chance(0.3) {
                layers.removeAllObjects()
                return "no layers"
            }
            guard !strokes.isEmpty else { return mutateGeneric(root) }
            let key = pick(["points", "erasures", "fillRects", "excludedAreas"])
            pick(strokes)[key] = NSMutableArray()
            return "empty \(key)"
        }
    }

    private func mutateRaster(_ root: Any) -> String {
        guard let document = root as? NSMutableDictionary else { return mutateGeneric(root) }
        let strokes = Self.layerStrokes(document)
        guard !strokes.isEmpty else { return mutateGeneric(root) }
        let stroke = pick(strokes)
        let raster = (stroke["raster"] as? NSMutableDictionary) ?? NSMutableDictionary(dictionary: [
            "png": plainPreview.base64EncodedString(),
            "bounds": Self.array([Self.array([10, 10]), Self.array([40, 40])])
        ])
        stroke["raster"] = raster
        switch int(0...6) {
        case 0:
            raster["png"] = Data((0..<int(0...64)).map { _ in byte() }).base64EncodedString()
            return "raster png: random bytes"
        case 1:
            raster["png"] = Data(plainPreview.prefix(int(8...max(8, plainPreview.count - 1)))).base64EncodedString()
            return "raster png: truncated"
        case 2:
            raster["png"] = pick(["", "!!not base64!!"])
            return "raster png: empty or not base64"
        case 3 where chance(0.3):
            let bomb = chance(0.5)
            raster["png"] = (bomb ? bombPNG : declaredHugePNG).base64EncodedString()
            return bomb ? "raster png: decodes to 1 GiB" : "raster png: declares 10⁶ × 10⁶ pixels"
        default:
            let value = extremeNumber()
            if let bounds = raster["bounds"] as? NSMutableArray, bounds.count == 2,
               let part = bounds[int(0...1)] as? NSMutableArray, part.count == 2 {
                part[int(0...1)] = value
            } else {
                raster["bounds"] = Self.array([Self.array([value, 0]), Self.array([10, 10])])
            }
            return "raster bounds value = \(describeValue(value))"
        }
    }

    /// Any value: retyped, removed, duplicated, emptied or given an edge value.
    private func mutateGeneric(_ root: Any) -> String {
        let slots = Self.slots(in: root)
        guard !slots.isEmpty else { return "nothing to mutate" }
        let slot = pick(slots)
        let value = slot.value
        let replacement: Any
        if Self.isBool(value) {
            replacement = pick([!((value as? NSNumber)?.boolValue ?? false), 1, "true", NSNull()] as [Any])
        } else if value is NSNumber {
            replacement = chance(0.7) ? extremeNumber() : pick(["1", NSNull(), true] as [Any])
        } else if value is String {
            replacement = pick(["", "x", UUID().uuidString, "00000000-0000-0000-0000-000000000000", "not-a-uuid",
                                String(repeating: "a", count: 10_000), "\u{0}", "🎨", "nan"] as [Any])
        } else if let array = value as? NSMutableArray {
            switch int(0...4) {
            case 0 where array.count > 0:
                array.removeObject(at: int(0...(array.count - 1)))
                return "\(slot.path): element removed"
            case 1 where array.count > 0:
                array.add(Self.deepCopy(array[int(0...(array.count - 1))]))
                return "\(slot.path): element duplicated"
            case 2:
                array.removeAllObjects()
                return "\(slot.path) emptied"
            case 3:
                array.setArray(array.reverseObjectEnumerator().allObjects)
                return "\(slot.path) reversed"
            default:
                replacement = pick([NSNull(), "x", 0, NSMutableDictionary()] as [Any])
            }
        } else if let dictionary = value as? NSMutableDictionary {
            let keys = dictionary.allKeys.compactMap { $0 as? String }
            if !keys.isEmpty, chance(0.6) {
                let key = pick(keys)
                dictionary.removeObject(forKey: key)
                return "\(slot.path).\(key) removed"
            }
            replacement = pick([NSNull(), NSMutableArray(), "x"] as [Any])
        } else {
            replacement = pick([0, "", NSMutableDictionary()] as [Any])
        }
        slot.set(replacement)
        return "\(slot.path) = \(describeValue(replacement))"
    }

    private func havoc(_ data: inout Data) {
        guard !data.isEmpty else {
            data = Data("{}".utf8)
            return
        }
        let offset = int(0...(data.count - 1))
        switch int(0...6) {
        case 0:
            data[offset] ^= UInt8(1) << UInt8(int(0...7))
        case 1:
            let token = pick([",", "]", "}", "\"", "null", "1e999", "[", "{", "-", "0", "\\u0000", "\u{FEFF}"])
            data.insert(contentsOf: Data(token.utf8), at: offset)
        case 2:
            let length = int(1...min(64, data.count - offset))
            data.removeSubrange(offset..<(offset + length))
        case 3:
            let length = int(1...min(64, data.count - offset))
            let chunk = data.subdata(in: offset..<(offset + length))
            data.insert(contentsOf: chunk, at: int(0...data.count))
        case 4:
            data.removeSubrange(offset..<data.count)
        case 5:
            data[offset] = pick(Array("0123456789.-eE".utf8))
        default:
            // Splice: this document's head with the previous document's tail.
            guard !lastDocument.isEmpty else { return }
            let cut = int(0...(lastDocument.count - 1))
            data.replaceSubrange(offset..<data.count, with: lastDocument.subdata(in: cut..<lastDocument.count))
        }
    }

    /// Previews `PaintProject.decode` accepts (PNG signature) whose canvas size metadata
    /// is odd, or previews it should refuse.
    private func weirdPreview() -> Data {
        let descriptions = [
            "{\"canvasWidthPoints\":2048,\"canvasHeightPoints\":2048}",
            "{\"canvasWidthPoints\":2048.0001,\"canvasHeightPoints\":10}",
            "{\"canvasWidthPoints\":1e999,\"canvasHeightPoints\":10}",
            "{\"canvasWidthPoints\":4.9e-324,\"canvasHeightPoints\":4.9e-324}",
            "{\"canvasWidthPoints\":1e-300,\"canvasHeightPoints\":1}",
            "{\"canvasWidthPoints\":-1,\"canvasHeightPoints\":10}",
            "{\"canvasWidthPoints\":\"300\",\"canvasHeightPoints\":300}",
            "{\"canvasWidthPoints\":true,\"canvasHeightPoints\":1}",
            "{\"canvasWidthPoints\":300}",
            "[]", "not json", "",
            String(repeating: "[", count: 100_000)
        ]
        switch int(0...5) {
        case 0: return Data(Self.pngSignature)
        case 1: return Data(plainPreview.prefix(int(8...max(8, plainPreview.count - 1))))
        case 2: return Data("not a png".utf8)
        default: return Self.png(width: int(1...8), height: int(1...8), description: pick(descriptions)) ?? plainPreview
        }
    }

    // MARK: JSON tree helpers

    private static func slots(in root: Any) -> [JSONSlot] {
        var result: [JSONSlot] = []
        func visit(_ value: Any, _ path: String) {
            if let dictionary = value as? NSMutableDictionary {
                for case let key as String in dictionary.allKeys {
                    let child = path + "." + key
                    result.append(JSONSlot(dictionary: dictionary, array: nil, key: key, index: 0, path: child))
                    if let inner = dictionary[key] { visit(inner, child) }
                }
            } else if let array = value as? NSMutableArray {
                for index in 0..<array.count {
                    let child = path + "." + String(index)
                    result.append(JSONSlot(dictionary: nil, array: array, key: "", index: index, path: child))
                    visit(array[index], child)
                }
            }
        }
        visit(root, "")
        return result
    }

    private static func isBool(_ value: Any) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func isNumber(_ value: Any) -> Bool { value is NSNumber && !isBool(value) }

    private static func array(_ values: [Any]) -> NSMutableArray { NSMutableArray(array: values) }

    private static func dictionaries(_ array: NSMutableArray) -> [NSMutableDictionary] {
        array.compactMap { $0 as? NSMutableDictionary }
    }

    /// Strokes the decoder reads as layer content (or the legacy top-level list).
    private static func layerStrokes(_ document: NSMutableDictionary) -> [NSMutableDictionary] {
        if let layers = document["layers"] as? NSMutableArray {
            return dictionaries(layers).flatMap { layer in (layer["strokes"] as? NSMutableArray).map(dictionaries) ?? [] }
        }
        return (document["strokes"] as? NSMutableArray).map(dictionaries) ?? []
    }

    /// Layer strokes, their inline erasers and the eraser table.
    private static func allStrokes(_ document: NSMutableDictionary) -> [NSMutableDictionary] {
        var result: [NSMutableDictionary] = []
        func add(_ stroke: NSMutableDictionary) {
            result.append(stroke)
            if let erasers = stroke["erasures"] as? NSMutableArray { dictionaries(erasers).forEach(add) }
        }
        layerStrokes(document).forEach(add)
        if let table = document["erasers"] as? NSMutableArray { dictionaries(table).forEach(add) }
        return result
    }

    private static func reference(_ id: String) -> NSMutableDictionary {
        NSMutableDictionary(dictionary: [
            "id": id,
            "transform": NSMutableDictionary(dictionary: ["a": 1, "b": 0, "c": 0, "d": 1, "tx": 0, "ty": 0])
        ])
    }

    /// Adds `stroke` to the eraser table and returns its ID.
    private static func addTableEntry(_ stroke: NSMutableDictionary, to document: NSMutableDictionary) -> String {
        let table = (document["erasers"] as? NSMutableArray) ?? NSMutableArray()
        document["erasers"] = table
        let id = (stroke["id"] as? String) ?? UUID().uuidString
        stroke["id"] = id
        table.add(stroke)
        return id
    }

    private func jsonEraser() -> NSMutableDictionary {
        guard let data = try? JSONEncoder().encode(randomStroke(.eraser)),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.mutableContainers]) as? NSMutableDictionary
        else { return NSMutableDictionary() }
        return object
    }

    private static func deepCopy(_ value: Any) -> Any {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let copy = try? JSONSerialization.jsonObject(with: data, options: [.mutableContainers, .fragmentsAllowed])
        else { return value }
        return copy
    }

    // MARK: PNG

    private static let pngSignature: [UInt8] = [137, 80, 78, 71, 13, 10, 26, 10]

    static func png(width: Int, height: Int, description: String?) -> Data? {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 0.7)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil)
        else { return nil }
        var properties: [CFString: Any] = [:]
        if let description {
            properties[kCGImagePropertyPNGDictionary] = [kCGImagePropertyPNGDescription: description]
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// An RGBA PNG of zeros, compressed in 1 MB chunks so the pixels never exist at once here.
    static func zeroPNG(width: Int, height: Int) -> Data? {
        zlibZeros(count: height * (1 + width * 4)).map { pngFile(width: width, height: height, idat: $0) }
    }

    /// A zlib stream of `count` zero bytes.
    static func zlibZeros(count: Int) -> Data? {
        var output = Data([0x78, 0x01])
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            return nil
        }
        defer { compression_stream_destroy(stream) }
        let chunk = 1 << 20
        let zeros = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        zeros.initialize(repeating: 0, count: chunk)
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer {
            zeros.deallocate()
            buffer.deallocate()
        }
        var remaining = count
        while true {
            let take = min(chunk, remaining)
            remaining -= take
            let finalize = remaining == 0
            stream.pointee.src_ptr = UnsafePointer(zeros)
            stream.pointee.src_size = take
            while true {
                stream.pointee.dst_ptr = buffer
                stream.pointee.dst_size = chunk
                let status = compression_stream_process(stream, finalize ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                guard status != COMPRESSION_STATUS_ERROR else { return nil }
                output.append(buffer, count: chunk - stream.pointee.dst_size)
                let done = finalize ? status == COMPRESSION_STATUS_END : stream.pointee.src_size == 0
                if done { break }
            }
            if finalize { break }
        }
        // Adler-32 of zeros: the sum stays 1 and the second sum grows by 1 per byte.
        let adler = UInt32(count % 65_521) << 16 | 1
        output.append(contentsOf: withUnsafeBytes(of: adler.bigEndian, Array.init))
        return output
    }

    static func pngFile(width: Int, height: Int, idat: Data) -> Data {
        var file = Data(pngSignature)
        func chunk(_ type: String, _ body: Data) {
            file.append(contentsOf: withUnsafeBytes(of: UInt32(body.count).bigEndian, Array.init))
            var typed = Data(type.utf8)
            typed.append(body)
            file.append(typed)
            file.append(contentsOf: withUnsafeBytes(of: pngCRC(typed).bigEndian, Array.init))
        }
        var header = Data()
        header.append(contentsOf: withUnsafeBytes(of: UInt32(width).bigEndian, Array.init))
        header.append(contentsOf: withUnsafeBytes(of: UInt32(height).bigEndian, Array.init))
        header.append(contentsOf: [8, 6, 0, 0, 0]) // 8-bit RGBA, deflate, no filter method, no interlace
        chunk("IHDR", header)
        chunk("IDAT", idat)
        chunk("IEND", Data())
        return file
    }

    private static let crcTable: [UInt32] = (0..<256).map { value in
        var c = UInt32(value)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    private static func pngCRC(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for byte in data { c = crcTable[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}

// MARK: - Entry point

@main
enum ProjectFuzz {
    static func main() {
        // Progress and findings reach a log file before a crash ends the process.
        setvbuf(stdout, nil, _IOLBF, 0)
        let options = ProjectFuzzOptions(arguments: Array(CommandLine.arguments.dropFirst()))
        installCrashCapture(path: options.crashFile, hangSeconds: options.hangSeconds)
        let fuzzer = ProjectFuzzer(options: options)
        exit(options.replay.isEmpty ? fuzzer.run() : fuzzer.replay(options.replay))
    }
}
