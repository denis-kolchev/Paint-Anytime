import Compression
import CoreGraphics
import Darwin
import Foundation

/// Fuzzes the Photoshop import: `PSDReader` alone (`--mode reader`) or the whole
/// `PhotoshopImport` pipeline (`--mode import`, built with `-D PSD_FUZZ_IMPORT`).
///
/// Inputs start as valid PSDs: generated here (Raw / PackBits / ZIP / ZIP with prediction,
/// 8 and 16 bit, RGB and Grayscale, user and real masks, groups, Unicode names, Lr16
/// blocks), written by `PSDWriter`, or read from a corpus folder. Most are then mutated:
/// length, count and rectangle fields get boundary values, and bytes are flipped, cut,
/// duplicated and spliced. An unmutated seed must decode to exactly the pixels written.
///
/// A trap or sanitizer report kills the process; the signal handler first writes the
/// input under test to `--crash-file`. Layers whose pixels would overflow `Int` or exceed
/// `--layer-budget-mb` are reported without decoding them (`--no-screen` decodes them).
/// Run through `Tests/fuzz-psd.sh`.

// MARK: - Crash capture

/// Inputs are capped so the signal handler can copy from a preallocated buffer.
private let maximumInputBytes = 4 << 20
private let crashBuffer = UnsafeMutableRawPointer.allocate(byteCount: maximumInputBytes, alignment: 16)
private var crashCount = 0
private var crashPath: UnsafeMutablePointer<CChar>?

/// Writes the current input to `path` when the process dies from a trap, an abort
/// (sanitizer reports abort) or a memory fault, then lets the signal kill the process.
private func installCrashCapture(path: String) {
    _ = crashBuffer
    crashPath = strdup(path)
    for signalNumber in [SIGTRAP, SIGILL, SIGABRT, SIGSEGV, SIGBUS, SIGFPE] {
        signal(signalNumber) { received in
            if let crashPath {
                let descriptor = open(crashPath, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
                if descriptor >= 0 {
                    _ = write(descriptor, crashBuffer, crashCount)
                    close(descriptor)
                }
            }
            signal(received, SIG_DFL)
            raise(received)
        }
    }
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
    FileHandle.standardError.write(Data("psd-fuzz: \(message)\n".utf8))
    exit(2)
}

private func uptime() -> Double { ProcessInfo.processInfo.systemUptime }

// MARK: - Options

struct FuzzOptions {
    enum Mode: String { case reader, `import` }

    var mode = Mode.reader
    var iterations: Int?
    var seconds = 120.0
    var seed = UInt64.random(in: 1...UInt64.max)
    var replay: [String] = []
    var findingsDirectory = ".agents/artifacts/fuzz/psd/findings"
    var corpusDirectory: String?
    var crashFile = ".agents/artifacts/fuzz/psd/crash-current.psd"
    var screens = true
    /// `--valid`: replayed files are valid PSDs, so the import must accept them.
    var replaysValidFiles = false
    var layerBudgetMB = 256
    var slowMilliseconds = 2_000.0

    init(arguments: [String]) {
        var index = 0
        func value() -> String {
            index += 1
            guard index < arguments.count else { fail("missing value for \(arguments[index - 1])") }
            return arguments[index]
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--mode":
                guard let mode = Mode(rawValue: value()) else { fail("--mode is reader or import") }
                self.mode = mode
            case "--iterations":
                guard let count = Int(value()), count > 0 else { fail("--iterations needs a positive number") }
                iterations = count
            case "--seconds":
                guard let seconds = Double(value()), seconds > 0 else { fail("--seconds needs a positive number") }
                self.seconds = seconds
            case "--seed":
                guard let seed = UInt64(value()) else { fail("--seed needs an unsigned number") }
                self.seed = seed
            case "--findings": findingsDirectory = value()
            case "--corpus": corpusDirectory = value()
            case "--crash-file": crashFile = value()
            case "--no-screen": screens = false
            case "--valid": replaysValidFiles = true
            case "--layer-budget-mb":
                guard let budget = Int(value()), budget > 0 else { fail("--layer-budget-mb needs a positive number") }
                layerBudgetMB = budget
            case "--slow-ms":
                guard let limit = Double(value()), limit > 0 else { fail("--slow-ms needs a positive number") }
                slowMilliseconds = limit
            case "--replay":
                replay = Array(arguments[(index + 1)...])
                index = arguments.count
                continue
            default:
                fail("unknown option \(arguments[index])")
            }
            index += 1
        }
        #if !PSD_FUZZ_IMPORT
        if mode == .import { fail("import mode needs the import build: Tests/fuzz-psd.sh import") }
        #endif
    }
}

// MARK: - Random numbers

/// Deterministic for a given `--seed`, so a run can be repeated.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

// MARK: - Byte writer with mutation targets

/// A field the mutator should target, with the kind of values worth trying there.
struct Field {
    /// `rect`: 16 bytes, top, left, bottom, right, edited together.
    enum Kind { case coordinate, length, count, value, rect }
    let offset: Int
    let width: Int
    let kind: Kind
}

/// Big-endian bytes, remembering where lengths, counts and rectangles were written.
struct ByteWriter {
    var data = Data()
    var fields: [Field] = []
    var count: Int { data.count }

    mutating func u8(_ value: UInt8, _ kind: Field.Kind? = nil) {
        mark(1, kind)
        data.append(value)
    }

    mutating func u16(_ value: UInt16, _ kind: Field.Kind? = nil) {
        mark(2, kind)
        data.append(UInt8(value >> 8))
        data.append(UInt8(value & 0xFF))
    }

    mutating func u32(_ value: UInt32, _ kind: Field.Kind? = nil) {
        mark(4, kind)
        for shift: UInt32 in [24, 16, 8, 0] { data.append(UInt8((value >> shift) & 0xFF)) }
    }

    mutating func i16(_ value: Int16, _ kind: Field.Kind? = nil) { u16(UInt16(bitPattern: value), kind) }
    mutating func i32(_ value: Int32, _ kind: Field.Kind? = nil) { u32(UInt32(bitPattern: value), kind) }
    mutating func ascii(_ text: String) { data.append(contentsOf: Array(text.utf8)) }
    mutating func bytes(_ bytes: [UInt8]) { data.append(contentsOf: bytes) }
    mutating func zeros(_ count: Int) { data.append(contentsOf: [UInt8](repeating: 0, count: count)) }

    /// Writes a placeholder u32 length; `endLength` fills in what was written after it.
    mutating func beginLength() -> Int {
        let offset = data.count
        u32(0, .length)
        return offset
    }

    mutating func endLength(_ offset: Int) {
        let length = UInt32(data.count - offset - 4)
        for (index, shift) in ([24, 16, 8, 0] as [UInt32]).enumerated() {
            data[offset + index] = UInt8((length >> shift) & 0xFF)
        }
    }

    mutating func append(_ other: ByteWriter) {
        let base = data.count
        fields += other.fields.map { Field(offset: $0.offset + base, width: $0.width, kind: $0.kind) }
        data.append(other.data)
    }

    /// A tagged block ("8BIM", key, length), padded to four bytes inside its length.
    mutating func block(_ key: String, _ body: (inout ByteWriter) -> Void) {
        ascii("8BIM")
        ascii(key)
        let length = beginLength()
        body(&self)
        while (data.count - length - 4) % 4 != 0 { data.append(0) }
        endLength(length)
    }

    mutating func rect(_ rect: PSDReader.Rect) {
        mark(16, .rect)
        for value in [rect.top, rect.left, rect.bottom, rect.right] {
            i32(Int32(clamping: value), .coordinate)
        }
    }

    private mutating func mark(_ width: Int, _ kind: Field.Kind?) {
        if let kind { fields.append(Field(offset: data.count, width: width, kind: kind)) }
    }
}

// MARK: - Generated documents

struct MaskSpec {
    var rect: PSDReader.Rect
    var defaultValue: UInt8
    var isDisabled: Bool
    /// Stored as the "real" user mask (channel -3) after a vector mask's fields.
    var isReal: Bool
    var plane: [UInt8]
}

struct LayerSpec {
    var name = ""
    var rect = PSDReader.Rect()
    /// One plane for Grayscale, three for RGB, each `rect.width × rect.height`.
    var colors: [[UInt8]] = []
    var alpha: [UInt8]?
    var mask: MaskSpec?
    var section = PSDReader.Section.none
    var opacity: UInt8 = 255
    var isClipped = false
    var isHidden = false
    var locksTransparency = false
    var blendMode = "norm"
    var unicodeName = false
    var fillOpacity: UInt8?
    var extraBlock: String?
}

struct DocumentSpec {
    var width: Int
    var height: Int
    var depth: Int
    var mode: PSDReader.ColorMode
    var layers: [LayerSpec]
    /// A negative count means the first alpha channel holds the merged transparency.
    var negativeCount: Bool
    /// Layers in an "Lr16"/"Layr" block after an empty layer info, as 16-bit files do.
    var globalBlock: Bool
    var compositeAlpha: Bool
    var resolution: UInt32?
    var resolutionInCentimeters: Bool
    var icc: Data?
}

struct ExpectedLayer {
    /// Nil: not compared (PSDWriter's naming is its own business).
    var name: String?
    var rect: PSDReader.Rect
    var pixels: [UInt8]?
    var tolerance: UInt8
    /// Colour is undefined where a straight-alpha writer stored transparent pixels.
    var colorOnlyWhenOpaque: Bool
}

struct Expectation {
    var width: Int
    var height: Int
    var layers: [ExpectedLayer]
}

struct Input {
    var data: Data
    var fields: [Field]
    var expectation: Expectation?
}

struct Finding {
    let signature: String
    let detail: String
}

// MARK: - Fuzzer

final class Fuzzer {
    let options: FuzzOptions
    var rng: SplitMix64
    var corpus: [Data] = []
    var counts: [String: Int] = [:]
    var details: [String: String] = [:]
    /// Import mode: how inputs ended, so a run that only exercises refusals is visible.
    var importOutcomes: [String: Int] = [:]
    private var lastInput = Data()
    #if PSD_FUZZ_IMPORT
    private let importURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("psd-fuzz-\(getpid()).psd")
    #endif

    private lazy var sRGBProfile = CGColorSpace(name: CGColorSpace.sRGB)?.copyICCData() as Data?
    private lazy var displayP3Profile = CGColorSpace(name: CGColorSpace.displayP3)?.copyICCData() as Data?

    init(options: FuzzOptions) {
        self.options = options
        rng = SplitMix64(state: options.seed)
        if let folder = options.corpusDirectory,
           let names = try? FileManager.default.contentsOfDirectory(atPath: folder) {
            for name in names.sorted() where name.lowercased().hasSuffix(".psd") {
                let path = (folder as NSString).appendingPathComponent(name)
                if let data = FileManager.default.contents(atPath: path), data.count <= maximumInputBytes {
                    corpus.append(data)
                }
            }
        }
    }

    // MARK: Runs

    func run() -> Int32 {
        try? FileManager.default.createDirectory(atPath: options.findingsDirectory, withIntermediateDirectories: true)
        let iterations = options.iterations ?? 50_000
        print("PSD fuzz: mode \(options.mode.rawValue), seed \(options.seed), up to \(iterations) inputs "
              + "or \(Int(options.seconds)) s, corpus \(corpus.count) file(s)")
        let start = uptime()
        var done = 0
        while done < iterations, uptime() - start < options.seconds {
            var input = nextInput()
            if chance(0.85) {
                mutate(&input.data, fields: input.fields)
                input.expectation = nil
            }
            if input.data.count > maximumInputBytes { input.data = Data(input.data.prefix(maximumInputBytes)) }
            lastInput = input.data
            for finding in test(input.data, expectation: input.expectation) { record(finding, input: input.data) }
            done += 1
            if done % 5_000 == 0 { print("  \(done) inputs, \(counts.count) finding kind(s)") }
        }
        print("Done: \(done) inputs in \(Int(uptime() - start)) s, seed \(options.seed).")
        for outcome in importOutcomes.keys.sorted() { print("  \(outcome): \(importOutcomes[outcome]!)") }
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

    func replay(_ paths: [String]) -> Int32 {
        var failed = false
        for path in paths {
            guard let data = FileManager.default.contents(atPath: path) else {
                print("\(path): cannot read")
                failed = true
                continue
            }
            let findings = test(data, expectation: nil, isValid: options.replaysValidFiles)
            if findings.isEmpty {
                print("\(path): ok")
            } else {
                failed = true
                for finding in findings { print("\(path): [\(finding.signature)] \(finding.detail)") }
            }
        }
        return failed ? 1 : 0
    }

    private func record(_ finding: Finding, input: Data) {
        counts[finding.signature, default: 0] += 1
        guard counts[finding.signature] == 1 else { return }
        details[finding.signature] = finding.detail
        let base = URL(fileURLWithPath: options.findingsDirectory).appendingPathComponent(finding.signature)
        try? input.write(to: base.appendingPathExtension("psd"))
        try? "\(finding.detail)\nseed \(options.seed)\n"
            .write(to: base.appendingPathExtension("txt"), atomically: true, encoding: .utf8)
        print("NEW [\(finding.signature)] \(finding.detail)\n    input: \(base.path).psd")
    }

    // MARK: Checks

    func test(_ input: Data, expectation: Expectation?, isValid: Bool = false) -> [Finding] {
        setCurrentInput(input)
        let started = uptime()
        var (findings, screened) = checkReader(input, expectation: expectation)
        #if PSD_FUZZ_IMPORT
        if options.mode == .import, !screened { findings += checkImport(input, isSeed: isValid || expectation != nil) }
        #endif
        _ = screened
        let milliseconds = (uptime() - started) * 1_000
        if milliseconds > options.slowMilliseconds {
            findings.append(Finding(signature: "slow", detail: "\(Int(milliseconds)) ms for one \(input.count)-byte input"))
        }
        return findings
    }

    /// `screened`: the input asks for an allocation the screen refused, so nothing was decoded.
    private func checkReader(_ input: Data, expectation: Expectation?) -> (findings: [Finding], screened: Bool) {
        let reader: PSDReader
        do {
            reader = try PSDReader(data: input)
        } catch {
            guard expectation != nil else { return ([], false) }
            return ([Finding(signature: "seed-rejected",
                             detail: "PSDReader threw \(error) for an unmutated seed (check the generator first)")], false)
        }
        var findings: [Finding] = []
        if !(1...PSDWriter.maximumSide).contains(reader.width) || !(1...PSDWriter.maximumSide).contains(reader.height)
            || ![8, 16].contains(reader.depth) {
            findings.append(Finding(signature: "reader-invariant",
                                    detail: "accepted \(reader.width)×\(reader.height), depth \(reader.depth)"))
        }
        if options.screens, let finding = screen(reader) { return (findings + [finding], true) }

        var compares = false
        if let expectation {
            if reader.width != expectation.width || reader.height != expectation.height
                || reader.layers.count != expectation.layers.count {
                findings.append(Finding(signature: "seed-mismatch", detail: "read \(reader.width)×\(reader.height) "
                                        + "with \(reader.layers.count) layers, wrote \(expectation.width)×\(expectation.height) "
                                        + "with \(expectation.layers.count) (check the generator first)"))
            } else {
                compares = true
            }
        }
        for (index, layer) in reader.layers.enumerated() {
            let pixels: [UInt8]?
            do {
                pixels = try reader.pixels(of: layer)
            } catch {
                if expectation != nil {
                    findings.append(Finding(signature: "seed-mismatch", detail: "layer \(index) of a seed threw \(error)"))
                }
                continue
            }
            if let pixels, pixels.count != layer.rect.width * layer.rect.height * 4 {
                findings.append(Finding(signature: "pixel-count", detail: "layer \(index) returned \(pixels.count) "
                                        + "bytes for a \(layer.rect.width)×\(layer.rect.height) rect"))
            }
            if compares, let expectation, let problem = compare(layer, pixels, expectation.layers[index]) {
                findings.append(Finding(signature: "seed-mismatch", detail: "layer \(index): \(problem)"))
            }
        }
        return (findings, false)
    }

    /// Allocations `PSDReader.pixels(of:)` and `PhotoshopImport` would make, checked
    /// before making them: overflow traps, and a huge layer gets the app killed.
    private func screen(_ reader: PSDReader) -> Finding? {
        let budget = options.layerBudgetMB << 20
        var totalArea = 0
        for (index, layer) in reader.layers.enumerated() {
            let rect = layer.rect
            let area = rect.width.multipliedReportingOverflow(by: rect.height)
            let bytes = area.partialValue.multipliedReportingOverflow(by: 4)
            if area.overflow || bytes.overflow {
                return Finding(signature: "overflow-layer-area", detail: "layer \(index) rect \(describe(rect)): "
                               + "width × height × 4 overflows Int; PSDReader.pixels(of:) and PhotoshopImport's area sum trap")
            }
            if bytes.partialValue > budget {
                return Finding(signature: "memory-layer", detail: "layer \(index) rect \(describe(rect)) needs "
                               + "\(bytes.partialValue >> 20) MB of RGBA (budget \(options.layerBudgetMB) MB)")
            }
            if layer.section == .none, !layer.isAdjustment {
                let sum = totalArea.addingReportingOverflow(area.partialValue)
                if sum.overflow {
                    return Finding(signature: "overflow-total-area",
                                   detail: "PhotoshopImport's total layer area overflows Int at layer \(index)")
                }
                totalArea = sum.partialValue
            }
            if let mask = layer.mask, !mask.isDisabled, !rect.isEmpty, !mask.rect.isEmpty,
               layer.channels.contains(where: { $0.id == mask.channelID }) {
                let maskArea = mask.rect.width.multipliedReportingOverflow(by: mask.rect.height)
                let maskBytes = maskArea.partialValue.multipliedReportingOverflow(by: max(1, reader.depth / 8))
                if maskArea.overflow || maskBytes.overflow {
                    return Finding(signature: "overflow-mask-area",
                                   detail: "layer \(index) mask rect \(describe(mask.rect)) overflows Int")
                }
                if maskBytes.partialValue > budget {
                    return Finding(signature: "memory-mask", detail: "layer \(index) mask rect \(describe(mask.rect)) "
                                   + "needs \(maskBytes.partialValue >> 20) MB (budget \(options.layerBudgetMB) MB)")
                }
            }
        }
        return nil
    }

    private func compare(_ layer: PSDReader.Layer, _ pixels: [UInt8]?, _ expected: ExpectedLayer) -> String? {
        if let name = expected.name, layer.name != name { return "name \"\(layer.name)\", wrote \"\(name)\"" }
        if layer.rect != expected.rect { return "rect \(describe(layer.rect)), wrote \(describe(expected.rect))" }
        switch (pixels, expected.pixels) {
        case (nil, nil):
            return nil
        case let (pixels?, wanted?):
            guard pixels.count == wanted.count else { return "\(pixels.count) bytes, wrote \(wanted.count)" }
            for start in stride(from: 0, to: pixels.count, by: 4) {
                let alphaClose = Self.close(pixels[start + 3], wanted[start + 3], expected.tolerance)
                let checksColor = !expected.colorOnlyWhenOpaque || wanted[start + 3] == 255
                let colorClose = (0..<3).allSatisfy { Self.close(pixels[start + $0], wanted[start + $0], expected.tolerance) }
                if !alphaClose || (checksColor && !colorClose) {
                    return "pixel \(start / 4) is \(Array(pixels[start..<(start + 4)])), wrote \(Array(wanted[start..<(start + 4)]))"
                }
            }
            return nil
        default:
            return pixels == nil ? "no pixels, wrote some" : "pixels, wrote none"
        }
    }

    private static func close(_ a: UInt8, _ b: UInt8, _ tolerance: UInt8) -> Bool {
        (a > b ? a - b : b - a) <= tolerance
    }

    private func describe(_ rect: PSDReader.Rect) -> String {
        "(top \(rect.top), left \(rect.left), bottom \(rect.bottom), right \(rect.right))"
    }

    #if PSD_FUZZ_IMPORT
    /// `isSeed`: an unmutated, valid file, which must import.
    private func checkImport(_ input: Data, isSeed: Bool) -> [Finding] {
        do { try input.write(to: importURL) } catch { return [] }
        defer { try? FileManager.default.removeItem(at: importURL) }
        let imported: PhotoshopImport.Imported
        do {
            imported = try PhotoshopImport.project(from: importURL)
        } catch {
            importOutcomes["\(isSeed ? "seed" : "mutated") threw \(error)", default: 0] += 1
            guard isSeed else { return [] } // Refusing a damaged file is the expected outcome.
            return [Finding(signature: "seed-import-failed", detail: "a valid PSD did not import: \(error)")]
        }
        let kind = imported.notice == nil ? "layers" : imported.notice!.contains("single layer") ? "flattened" : "simplified"
        importOutcomes["\(isSeed ? "seed" : "mutated") imported (\(kind))", default: 0] += 1
        do {
            let document = try JSONDecoder().decode(CanvasDocument.self, from: imported.project.document)
            let size = document.canvasSize ?? .zero
            let limit = CGFloat(PhotoImportProtocol.maximumCanvasPixelSide) / 2
            if document.layers.isEmpty || !(size.width > 0 && size.width <= limit && size.height > 0 && size.height <= limit) {
                return [Finding(signature: "import-invariant",
                                detail: "imported \(document.layers.count) layer(s) on a \(size) canvas")]
            }
            _ = try PaintProject.decode(JSONEncoder().encode(imported.project))
        } catch {
            return [Finding(signature: "import-invariant", detail: "imported project does not read back: \(error)")]
        }
        return []
    }
    #endif

    // MARK: Random helpers

    private func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &rng) }
    private func chance(_ probability: Double) -> Bool { Double.random(in: 0..<1, using: &rng) < probability }
    private func byte() -> UInt8 { UInt8.random(in: 0...255, using: &rng) }
    private func pick<T>(_ values: [T]) -> T { values[int(0...(values.count - 1))] }

    // MARK: Inputs

    private func nextInput() -> Input {
        let roll = int(0...99)
        if roll < 12, !corpus.isEmpty { return Input(data: pick(corpus), fields: [], expectation: nil) }
        if roll < 27, let seed = writerSeed() { return seed }
        return generatedSeed()
    }

    /// A random, valid document and the pixels the reader must return for it.
    private func generatedSeed() -> Input {
        let width = int(1...48), height = int(1...48)
        let depth = chance(0.75) ? 8 : 16
        let mode: PSDReader.ColorMode = chance(0.8) ? .rgb : .grayscale
        var layers: [LayerSpec] = []
        for _ in 0..<int(0...4) { layers.append(pixelLayer(width: width, height: height, mode: mode)) }
        if !layers.isEmpty, chance(0.3) {
            // Bottom to top: the group's end marker, its layers, then its header.
            layers.insert(LayerSpec(name: "</Layer group>", section: .groupEnd, blendMode: "pass"),
                          at: int(0...(layers.count - 1)))
            layers.append(LayerSpec(name: "Group", section: chance(0.5) ? .openFolder : .closedFolder, blendMode: "pass"))
        }
        let icc: Data? = switch int(0...5) {
        case 0: sRGBProfile
        case 1: displayP3Profile
        case 2: Data((0..<int(1...64)).map { _ in byte() })
        default: nil
        }
        let document = DocumentSpec(
            width: width, height: height, depth: depth, mode: mode, layers: layers,
            negativeCount: chance(0.3), globalBlock: depth == 16 ? chance(0.7) : chance(0.1),
            compositeAlpha: chance(0.5), resolution: chance(0.5) ? pick([72, 144, 300] as [UInt32]) : nil,
            resolutionInCentimeters: chance(0.2), icc: icc)
        var writer = ByteWriter()
        encode(document, into: &writer)
        let expected = layers.map {
            ExpectedLayer(name: $0.name, rect: $0.rect, pixels: Self.expectedPixels($0, mode: mode),
                          tolerance: 0, colorOnlyWhenOpaque: false)
        }
        return Input(data: writer.data, fields: writer.fields,
                     expectation: Expectation(width: width, height: height, layers: expected))
    }

    private func pixelLayer(width: Int, height: Int, mode: PSDReader.ColorMode) -> LayerSpec {
        var layer = LayerSpec()
        layer.name = chance(0.5) ? "Layer \(int(1...99))"
            : String((0..<int(0...20)).map { _ in Character(UnicodeScalar(UInt8(int(32...126)))) })
        if !chance(0.08) {
            let rectWidth = int(1...min(48, width + 8)), rectHeight = int(1...min(48, height + 8))
            let left = int(-4...max(-4, width - 1)), top = int(-4...max(-4, height - 1))
            layer.rect = PSDReader.Rect(top: top, left: left, bottom: top + rectHeight, right: left + rectWidth)
        }
        let area = layer.rect.width * layer.rect.height
        layer.colors = (0..<(mode == .rgb ? 3 : 1)).map { _ in plane(count: area) }
        layer.alpha = chance(0.85) ? plane(count: area) : nil
        if !layer.rect.isEmpty, chance(0.3) {
            let top = layer.rect.top + int(-6...6), left = layer.rect.left + int(-6...6)
            let rect = PSDReader.Rect(top: top, left: left, bottom: top + int(0...40), right: left + int(0...40))
            layer.mask = MaskSpec(rect: rect, defaultValue: chance(0.5) ? 0 : 255, isDisabled: chance(0.15),
                                  isReal: chance(0.4), plane: plane(count: rect.width * rect.height))
        }
        layer.opacity = chance(0.7) ? 255 : byte()
        layer.isClipped = chance(0.15)
        layer.isHidden = chance(0.1)
        layer.locksTransparency = chance(0.1)
        layer.blendMode = chance(0.8) ? "norm" : pick(["mul ", "scrn", "over", "diss", "pass"])
        layer.unicodeName = chance(0.5)
        layer.fillOpacity = chance(0.2) ? byte() : nil
        layer.extraBlock = chance(0.15) ? pick(["lfx2", "levl", "vmsk"]) : nil
        return layer
    }

    /// Patterns that exercise PackBits repeats and literals and ZIP prediction.
    private func plane(count: Int) -> [UInt8] {
        guard count > 0 else { return [] }
        switch int(0...4) {
        case 0:
            return [UInt8](repeating: byte(), count: count)
        case 1:
            return (0..<count).map { _ in byte() }
        case 2:
            let step = int(1...9)
            return (0..<count).map { UInt8(truncatingIfNeeded: $0 * step) }
        case 3:
            var values: [UInt8] = []
            values.reserveCapacity(count)
            while values.count < count {
                values += [UInt8](repeating: byte(), count: min(int(1...200), count - values.count))
            }
            return values
        default:
            return (0..<count).map { _ in chance(0.1) ? byte() : 0 }
        }
    }

    /// What `PSDReader.pixels(of:)` returns: straight RGBA, opaque without a transparency
    /// channel, Grayscale copied to red, green and blue, an enabled mask multiplied in.
    static func expectedPixels(_ layer: LayerSpec, mode: PSDReader.ColorMode) -> [UInt8]? {
        let rect = layer.rect
        guard !rect.isEmpty else { return nil }
        let area = rect.width * rect.height
        var rgba = [UInt8](repeating: 255, count: area * 4)
        for channel in 0..<3 {
            let source = layer.colors[mode == .rgb ? channel : 0]
            for index in 0..<area { rgba[index * 4 + channel] = source[index] }
        }
        if let alpha = layer.alpha {
            for index in 0..<area { rgba[index * 4 + 3] = alpha[index] }
        }
        if let mask = layer.mask, !mask.isDisabled {
            for y in 0..<rect.height {
                let canvasY = rect.top + y
                for x in 0..<rect.width {
                    let canvasX = rect.left + x
                    var value = mask.defaultValue
                    if !mask.rect.isEmpty, canvasY >= mask.rect.top, canvasY < mask.rect.bottom,
                       canvasX >= mask.rect.left, canvasX < mask.rect.right {
                        value = mask.plane[(canvasY - mask.rect.top) * mask.rect.width + canvasX - mask.rect.left]
                    }
                    let index = (y * rect.width + x) * 4 + 3
                    rgba[index] = UInt8((Int(rgba[index]) * Int(value) + 127) / 255)
                }
            }
        }
        return rgba
    }

    // MARK: Encoding

    private func encode(_ document: DocumentSpec, into writer: inout ByteWriter) {
        let colorChannels = document.mode == .rgb ? 3 : 1
        let headerChannels = colorChannels + (document.compositeAlpha ? 1 : 0)
        writer.ascii("8BPS")
        writer.u16(1, .value)
        writer.zeros(6)
        writer.u16(UInt16(headerChannels), .count)
        writer.u32(UInt32(document.height), .coordinate)
        writer.u32(UInt32(document.width), .coordinate)
        writer.u16(UInt16(document.depth), .value)
        writer.u16(UInt16(document.mode.rawValue), .value)
        writer.u32(0, .length) // Colour mode data.

        let resources = writer.beginLength()
        if let resolution = document.resolution {
            var info = ByteWriter()
            info.u32(resolution << 16, .value)
            info.u16(document.resolutionInCentimeters ? 2 : 1, .value)
            info.u16(1)
            info.u32(resolution << 16, .value)
            info.u16(1)
            info.u16(1)
            resource(1005, info, into: &writer)
        }
        if let icc = document.icc {
            var profile = ByteWriter()
            profile.bytes(Array(icc))
            resource(1039, profile, into: &writer)
        }
        writer.endLength(resources)

        let section = writer.beginLength()
        if document.globalBlock {
            writer.u32(0, .length) // Empty layer info.
            writer.u32(0, .length) // Global layer mask info.
            writer.ascii("8BIM")
            writer.ascii(document.depth == 16 ? "Lr16" : "Layr")
            let block = writer.beginLength()
            writer.append(layerInfo(document))
            writer.endLength(block)
        } else {
            let info = writer.beginLength()
            writer.append(layerInfo(document))
            writer.endLength(info)
            writer.u32(0, .length) // Global layer mask info.
        }
        writer.endLength(section)

        // The flattened image ImageIO shows: raw, channel after channel.
        writer.u16(0, .value)
        let bytesPerSample = document.depth / 8
        var composite: [UInt8] = []
        composite.reserveCapacity(headerChannels * document.width * document.height * bytesPerSample)
        for channel in 0..<headerChannels {
            for index in 0..<(document.width * document.height) {
                let value = UInt8(truncatingIfNeeded: index * (channel + 3))
                composite.append(value)
                if bytesPerSample == 2 { composite.append(value) }
            }
        }
        writer.bytes(composite)
    }

    private func resource(_ id: UInt16, _ body: ByteWriter, into writer: inout ByteWriter) {
        writer.ascii("8BIM")
        writer.u16(id, .value)
        writer.u8(0, .length) // Empty Pascal name…
        writer.u8(0)          // …padded to an even size.
        let length = writer.beginLength()
        writer.append(body)
        writer.endLength(length)
        if body.count % 2 == 1 { writer.u8(0) }
    }

    /// Layer count, records, then every layer's channel data in record order.
    private func layerInfo(_ document: DocumentSpec) -> ByteWriter {
        var writer = ByteWriter()
        let count = Int16(document.layers.count)
        writer.i16(document.negativeCount ? -count : count, .count)
        var channelData: [ByteWriter] = []
        for layer in document.layers {
            let channels = encodeChannels(layer, document: document)
            record(layer, channels: channels, into: &writer)
            channelData += channels.map { $0.data }
        }
        for data in channelData { writer.append(data) }
        if writer.count % 2 == 1 { writer.u8(0) }
        return writer
    }

    private func record(_ layer: LayerSpec, channels: [(id: Int16, data: ByteWriter)], into writer: inout ByteWriter) {
        writer.rect(layer.rect)
        writer.u16(UInt16(channels.count), .count)
        for channel in channels {
            writer.i16(channel.id, .value)
            writer.u32(UInt32(channel.data.count), .length)
        }
        writer.ascii("8BIM")
        writer.ascii(layer.blendMode)
        writer.u8(layer.opacity, .value)
        writer.u8(layer.isClipped ? 1 : 0, .value)
        writer.u8((layer.locksTransparency ? 0x01 : 0) | (layer.isHidden ? 0x02 : 0), .value)
        writer.u8(0)

        let extra = writer.beginLength()
        if let mask = layer.mask {
            let length = writer.beginLength()
            if mask.isReal {
                // Vector mask fields first, then the real (pixel) mask's flags, default and rect.
                writer.rect(layer.rect)
                writer.u8(mask.defaultValue, .value)
                writer.u8(0, .value)
                writer.u8(mask.isDisabled ? 0x02 : 0, .value)
                writer.u8(mask.defaultValue, .value)
                writer.rect(mask.rect)
            } else {
                writer.rect(mask.rect)
                writer.u8(mask.defaultValue, .value)
                writer.u8(mask.isDisabled ? 0x02 : 0, .value)
                writer.zeros(2)
            }
            writer.endLength(length)
        } else {
            writer.u32(0, .length)
        }
        writer.u32(0, .length) // Blending ranges.
        let name = Array(layer.name.utf8.prefix(255))
        writer.u8(UInt8(name.count), .length)
        writer.bytes(name)
        writer.zeros((4 - (1 + name.count) % 4) % 4)

        if layer.unicodeName {
            let units = Array(layer.name.utf16)
            writer.block("luni") { body in
                body.u32(UInt32(units.count), .count)
                for unit in units { body.u16(unit) }
            }
        }
        if layer.section != .none {
            writer.block("lsct") { body in
                body.u32(UInt32(layer.section.rawValue), .value)
                body.ascii("8BIM")
                body.ascii(layer.blendMode)
            }
        }
        if let fill = layer.fillOpacity {
            writer.block("iOpa") { body in
                body.u8(fill, .value)
                body.zeros(3)
            }
        }
        if let key = layer.extraBlock {
            let payload = (0..<8).map { _ in byte() }
            writer.block(key) { body in body.bytes(payload) }
        }
        writer.endLength(extra)
    }

    private func encodeChannels(_ layer: LayerSpec, document: DocumentSpec) -> [(id: Int16, data: ByteWriter)] {
        let rect = layer.rect
        guard !rect.isEmpty else {
            let ids: [Int16] = document.mode == .rgb ? [-1, 0, 1, 2] : [-1, 0]
            return ids.map { ($0, Self.emptyChannel()) }
        }
        var channels: [(id: Int16, data: ByteWriter)] = []
        if let alpha = layer.alpha {
            channels.append((-1, channel(alpha, width: rect.width, height: rect.height, depth: document.depth)))
        }
        for (index, color) in layer.colors.enumerated() {
            channels.append((Int16(index), channel(color, width: rect.width, height: rect.height, depth: document.depth)))
        }
        if let mask = layer.mask {
            let data = mask.rect.isEmpty ? Self.emptyChannel()
                : channel(mask.plane, width: mask.rect.width, height: mask.rect.height, depth: document.depth)
            channels.append((mask.isReal ? -3 : -2, data))
        }
        channels.shuffle(using: &rng)
        return channels
    }

    private static func emptyChannel() -> ByteWriter {
        var writer = ByteWriter()
        writer.u16(0, .value)
        return writer
    }

    /// One channel with a random compression. 16-bit samples carry low bits the reader
    /// rounds away, so the expected 8-bit value stays exact.
    private func channel(_ samples: [UInt8], width: Int, height: Int, depth: Int) -> ByteWriter {
        var bytes: [UInt8]
        if depth == 8 {
            bytes = samples
        } else {
            bytes = []
            bytes.reserveCapacity(samples.count * 2)
            for value in samples {
                let noise: UInt16 = value < 255 && chance(0.5) ? UInt16(int(0...127)) : 0
                let wide = UInt16(value) * 257 + noise
                bytes.append(UInt8(wide >> 8))
                bytes.append(UInt8(wide & 0xFF))
            }
        }
        let bytesPerSample = depth / 8
        let rowBytes = width * bytesPerSample
        var writer = ByteWriter()
        let compression = int(0...3)
        switch compression {
        case 1:
            writer.u16(1, .value)
            let rows = (0..<height).map { Self.packBits(bytes[($0 * rowBytes)..<(($0 + 1) * rowBytes)]) }
            for row in rows { writer.u16(UInt16(row.count), .length) }
            for row in rows { writer.bytes(row) }
        case 2, 3:
            var source = bytes
            if compression == 3 { Self.predict(&source, rows: height, width: width, bytesPerSample: bytesPerSample) }
            if let deflated = Self.deflate(source) {
                writer.u16(UInt16(compression), .value)
                writer.bytes([0x78, 0x9C]) // zlib header; the reader skips it.
                writer.bytes(deflated)
            } else {
                writer.u16(0, .value)
                writer.bytes(bytes)
            }
        default:
            writer.u16(0, .value)
            writer.bytes(bytes)
        }
        return writer
    }

    static func packBits(_ row: ArraySlice<UInt8>) -> [UInt8] {
        var output: [UInt8] = []
        var index = row.startIndex
        while index < row.endIndex {
            var run = 1
            while index + run < row.endIndex, run < 128, row[index + run] == row[index] { run += 1 }
            if run >= 2 {
                output.append(UInt8(bitPattern: Int8(1 - run)))
                output.append(row[index])
                index += run
                continue
            }
            var end = index + 1
            while end < row.endIndex, end - index < 128, !(end + 1 < row.endIndex && row[end] == row[end + 1]) {
                end += 1
            }
            output.append(UInt8(end - index - 1))
            output.append(contentsOf: row[index..<end])
            index = end
        }
        return output
    }

    /// The inverse of the reader's `undoPrediction`: each sample minus the one to its left.
    static func predict(_ samples: inout [UInt8], rows: Int, width: Int, bytesPerSample: Int) {
        guard width > 1 else { return }
        for row in 0..<rows {
            let start = row * width * bytesPerSample
            if bytesPerSample == 1 {
                for index in stride(from: start + width - 1, to: start, by: -1) {
                    samples[index] = samples[index] &- samples[index - 1]
                }
            } else {
                for column in stride(from: width - 1, to: 0, by: -1) {
                    let index = start + column * 2
                    let value = UInt16(samples[index]) << 8 | UInt16(samples[index + 1])
                    let previous = UInt16(samples[index - 2]) << 8 | UInt16(samples[index - 1])
                    let delta = value &- previous
                    samples[index] = UInt8(delta >> 8)
                    samples[index + 1] = UInt8(delta & 0xFF)
                }
            }
        }
    }

    /// Raw deflate, as `compression_decode_buffer` reads after the zlib header.
    static func deflate(_ bytes: [UInt8]) -> [UInt8]? {
        guard !bytes.isEmpty else { return nil }
        var output = [UInt8](repeating: 0, count: bytes.count * 2 + 1_024)
        let size = output.withUnsafeMutableBufferPointer { destination in
            bytes.withUnsafeBufferPointer { source in
                compression_encode_buffer(destination.baseAddress!, destination.count,
                                          source.baseAddress!, source.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard size > 0 else { return nil }
        return Array(output.prefix(size))
    }

    // MARK: PSDWriter seeds

    /// A file from the app's own exporter, with the layers it must read back.
    private func writerSeed() -> Input? {
        let width = int(1...40), height = int(1...40)
        guard var writer = try? PSDWriter(width: width, height: height, resolution: 72) else { return nil }
        var expected: [ExpectedLayer] = []
        var composite: CGImage?
        for _ in 0..<int(1...3) {
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            for _ in 0..<int(0...3) {
                let left = int(0...(width - 1)), top = int(0...(height - 1))
                let right = int((left + 1)...width), bottom = int((top + 1)...height)
                let color = [byte(), byte(), byte(), 255]
                for y in top..<bottom {
                    for x in left..<right { rgba.replaceSubrange(((y * width + x) * 4)..<((y * width + x) * 4 + 4), with: color) }
                }
            }
            guard let image = Self.image(rgba, width: width, height: height),
                  (try? writer.appendLayer(name: "Layer", image: image, opacity: 1, isVisible: true,
                                           locksTransparency: false)) != nil
            else { return nil }
            composite = composite ?? image
            expected.append(Self.expectedWriterLayer(rgba, width: width, height: height))
        }
        guard let composite, let data = try? writer.data(composite: composite, isOpaque: false) else { return nil }
        // The writer's own byte layout is unknown here, so only bytes are mutated.
        return Input(data: data, fields: [], expectation: Expectation(width: width, height: height, layers: expected))
    }

    private static func image(_ rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        // Pixels are either opaque or fully transparent with zero colour, so they are
        // valid premultiplied values too.
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: space, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    /// PSDWriter crops each layer to its painted pixels; an unpainted layer has no rect.
    private static func expectedWriterLayer(_ rgba: [UInt8], width: Int, height: Int) -> ExpectedLayer {
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            for x in 0..<width where rgba[(y * width + x) * 4 + 3] != 0 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX else {
            return ExpectedLayer(name: nil, rect: PSDReader.Rect(), pixels: nil, tolerance: 1, colorOnlyWhenOpaque: true)
        }
        var pixels: [UInt8] = []
        for y in minY...maxY {
            let start = (y * width + minX) * 4
            pixels += rgba[start..<(start + (maxX - minX + 1) * 4)]
        }
        return ExpectedLayer(name: nil, rect: PSDReader.Rect(top: minY, left: minX, bottom: maxY + 1, right: maxX + 1),
                             pixels: pixels, tolerance: 1, colorOnlyWhenOpaque: true)
    }

    // MARK: Mutation

    private static let coordinateValues: [Int64] = [
        0, 1, -1, 30_000, 30_001, -30_001, 65_535, 120_001, 1 << 20, Int64(Int32.max), Int64(Int32.min)
    ]
    private static let interesting16: [UInt64] = [0, 1, 2, 0x7F, 0x80, 0xFF, 0x7FFF, 0x8000, 0xFFFF]
    private static let interesting32: [UInt64] = [0, 1, 0xFFFF, 0x1_0000, 30_000, 30_001, 0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF]

    private func mutate(_ data: inout Data, fields: [Field]) {
        // Field edits first: byte edits below shift offsets.
        let fieldEdits = fields.isEmpty ? 0 : int(0...3)
        for _ in 0..<fieldEdits { mutateField(&data, pick(fields)) }
        for _ in 0..<(fieldEdits == 0 ? int(1...4) : int(0...2)) { havoc(&data) }
        if data.isEmpty { data = Data("8BPS".utf8) }
    }

    private func mutateField(_ data: inout Data, _ field: Field) {
        guard field.offset + field.width <= data.count else { return }
        if field.kind == .rect {
            mutateRect(&data, at: field.offset)
            return
        }
        let current = Self.read(data, at: field.offset, width: field.width)
        let value: UInt64
        switch field.kind {
        case .rect:
            return
        case .coordinate:
            let signed = Self.signExtended(current, width: field.width)
            value = UInt64(bitPattern: chance(0.3) ? signed + Int64(int(-3...3)) : pick(Self.coordinateValues))
        case .length:
            let candidates: [UInt64] = [0, 1, 2, current &+ 1, current &- 1, current &+ 2, current &* 2, current / 2,
                                        0xFFFF_FFFF, 0x7FFF_FFFF, 0x8000_0000, UInt64(data.count), UInt64(int(0...255))]
            value = pick(candidates)
        case .count:
            let candidates: [UInt64] = [0, 1, current &+ 1, current &- 1, 0x7FFF, 0x8000, 0xFFFF, 56, 57, 255]
            value = pick(candidates)
        case .value:
            value = chance(0.5) ? current ^ (1 << UInt64(int(0...(field.width * 8 - 1))))
                : UInt64.random(in: 0...UInt64.max, using: &rng)
        }
        Self.write(value, to: &data, at: field.offset, width: field.width)
    }

    /// Rectangles a single coordinate edit rarely makes: both sides huge, exactly at the
    /// format's limits, inverted, or every corner at a boundary value.
    private func mutateRect(_ data: inout Data, at offset: Int) {
        let rect = (0..<4).map { Self.signExtended(Self.read(data, at: offset + $0 * 4, width: 4), width: 4) }
        let side = pick([30_000, 30_001, 120_000, 120_001, 65_536, 1 << 20] as [Int64])
        let corners: [Int64] = switch int(0...3) {
        case 0: [Int64(Int32.min), Int64(Int32.min), Int64(Int32.max), Int64(Int32.max)]
        case 1: [rect[0], rect[1], rect[0] + side, rect[1] + pick([1, side])]
        case 2: [rect[2], rect[3], rect[0], rect[1]]
        default: (0..<4).map { _ in pick(Self.coordinateValues) }
        }
        for (index, corner) in corners.enumerated() {
            Self.write(UInt64(bitPattern: Int64(Int32(clamping: corner))), to: &data, at: offset + index * 4, width: 4)
        }
    }

    private func havoc(_ data: inout Data) {
        guard !data.isEmpty else { return }
        let offset = int(0...(data.count - 1))
        switch int(0...7) {
        case 0:
            data[offset] ^= UInt8(1) << UInt8(int(0...7))
        case 1:
            data[offset] = pick([0, 1, 0x7F, 0x80, 0xFF])
        case 2:
            Self.write(pick(Self.interesting16), to: &data, at: offset, width: 2)
        case 3:
            Self.write(pick(Self.interesting32), to: &data, at: offset, width: 4)
        case 4:
            let length = int(1...min(64, data.count - offset))
            data.removeSubrange(offset..<(offset + length))
        case 5:
            let length = int(1...min(64, data.count - offset))
            let chunk = data.subdata(in: offset..<(offset + length))
            data.insert(contentsOf: chunk, at: int(0...data.count))
        case 6:
            data.removeSubrange(offset..<data.count)
        default:
            // Splice: this input's head with the previous input's tail.
            guard !lastInput.isEmpty else { return }
            let cut = int(0...(lastInput.count - 1))
            data.replaceSubrange(offset..<data.count, with: lastInput.subdata(in: cut..<lastInput.count))
        }
    }

    private static func read(_ data: Data, at offset: Int, width: Int) -> UInt64 {
        (0..<width).reduce(0) { $0 << 8 | UInt64(data[offset + $1]) }
    }

    private static func write(_ value: UInt64, to data: inout Data, at offset: Int, width: Int) {
        guard offset + width <= data.count else { return }
        for index in 0..<width {
            data[offset + index] = UInt8(truncatingIfNeeded: value >> UInt64(8 * (width - 1 - index)))
        }
    }

    private static func signExtended(_ value: UInt64, width: Int) -> Int64 {
        switch width {
        case 1: Int64(Int8(truncatingIfNeeded: value))
        case 2: Int64(Int16(truncatingIfNeeded: value))
        case 4: Int64(Int32(truncatingIfNeeded: value))
        default: Int64(bitPattern: value)
        }
    }
}

// MARK: - Entry point

@main
enum PSDFuzz {
    static func main() {
        let options = FuzzOptions(arguments: Array(CommandLine.arguments.dropFirst()))
        installCrashCapture(path: options.crashFile)
        let fuzzer = Fuzzer(options: options)
        exit(options.replay.isEmpty ? fuzzer.run() : fuzzer.replay(options.replay))
    }
}
