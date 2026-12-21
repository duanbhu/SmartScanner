import UIKit
import CryptoKit

final class PPOCRTextBackend: TextBackend {
    let providesConfidence = true
    let supportsLocalRefinement = true
    private let runtime = ONNXRuntime()
    private(set) var metrics: [String: Double] = [:]

    func recognize(_ image: CGImage) async throws -> [ScanLine] {
        try await recognize(image, settings: nil)
    }

    func recognize(_ image: CGImage, settings: ScanSettings?) async throws -> [ScanLine] {
        let run = try await runtime.run(image)
        let output = run.output
        metrics = ["modelLoadMs": run.modelLoadMs, "coldStart": run.coldStart ? 1 : 0,
            "detMs": output.detectionTime*1000, "detPreMs": output.detectionPreprocessTime*1000,
            "detInferMs": output.detectionInferenceTime*1000, "detPostMs": output.detectionPostprocessTime*1000,
            "recMs": output.recognitionTime*1000, "recPreMs": output.recognitionPreprocessTime*1000,
            "recInferMs": output.recognitionInferenceTime*1000, "recPostMs": output.recognitionPostprocessTime*1000,
            "ocrMs": output.totalTime*1000]
        let lines = output.results.map { result in
            let xs = result.polygon.map { CGFloat($0[0]) }
            let ys = result.polygon.map { CGFloat($0[1]) }
            let x = xs.min() ?? 0, y = ys.min() ?? 0
            return ScanLine(result.text, confidence: Double(result.confidence),
                box: CGRect(x: x, y: y, width: (xs.max() ?? x)-x, height: (ys.max() ?? y)-y),
                characterConfidences: result.characterConfidences, characterPositions: result.characterPositions)
        }
        guard let settings, settings.kinds == [.phone, .virtual] else { return lines }
        return await recover(image, results: output.results, lines: lines, settings: settings)
    }

    // 仅供手机号／虚拟号模式使用。检测框保留四角，避免用倾斜后的外接矩形估算行高。
    private struct Row {
        let result: OCRResult
        let box: CGRect
        let slope: CGFloat
        let height: CGFloat
        let width: CGFloat
        let digits: String

        init(_ result: OCRResult, box: CGRect) {
            self.result = result
            self.box = box
            let p = result.polygon
            width = max(1, CGFloat(p[1][0] - p[0][0]))
            height = max(1, CGFloat(p[3][1] - p[0][1]))
            slope = CGFloat(p[1][1] - p[0][1]) / width
            digits = result.text.filter { $0.isNumber }
        }

        func aligned(_ line: ScanLine, origin: CGFloat) -> ScanLine {
            let y = box.midY - slope * (box.midX - origin) - height/2
            return ScanLine(line.text, confidence: line.confidence,
                box: CGRect(x: box.minX, y: y, width: box.width, height: height),
                characterConfidences: line.characterConfidences, characterPositions: line.characterPositions)
        }

        var compressed: Bool {
            guard (9...15).contains(digits.count), digits.first == "1", result.confidence < 0.86,
                  width / height < CGFloat(digits.count) * 0.46,
                  !result.text.contains(where: { "*＊×^".contains($0) }) else { return false }
            return true
        }

        // 仅在首读漏字、复读保留全部已见数字且得到完整转接号时接受修正。
        func accepts(_ other: RecognitionEngineResult) -> Bool {
            guard other.confidence >= 0.93, other.confidence >= result.confidence + 0.10,
                  other.text.range(of: #"^[^\d*＊×^]*1[3-9][0-9]{9}(?:转|分机|[-_,， ]+)?[0-9]{3,4}$"#,
                                   options: .regularExpression) != nil else { return false }
            var remaining = digits[...]
            for c in other.text where c.isNumber && remaining.first == c { remaining.removeFirst() }
            return remaining.isEmpty
        }
    }

    private func recover(_ image: CGImage, results: [OCRResult], lines: [ScanLine], settings: ScanSettings) async -> [ScanLine] {
        guard !lines.isEmpty, lines.count <= 32 else { return lines }
        let rows = zip(results, lines).map { Row($0, box: $1.box) }
        if settings.phoneOrVirtual {
            if let pair = PhoneLayout.wrap(lines, slopes: rows.map(\.slope), heights: rows.map(\.height),
                                           phone: settings.phoneLineBreaks ?? settings.lineBreaks,
                                           ext: settings.extensionLineBreaks ?? settings.lineBreaks) {
                var retry: String?
                if pair.duplicate || lines[pair.tail].confidence < 0.60 {
                    let index = pair.duplicate ? pair.head : pair.tail
                    if let read = await reread(image, polygon: results[index].polygon, stretch: true), read.confidence >= 0.90 {
                        retry = read.text
                    }
                }
                // 疑似分机尾数无法核实时，不能先返回三位分机。
                guard let joined = pair.joined(lines, retry: retry) else {
                    return lines.indices.filter { $0 != pair.head }.map { lines[$0] }
                }
                metrics["numberRecovered"] = 1
                return joined
            }
            // 每帧最多补读一行。优先修复上方主行，完整行和掩码行不额外推理。
            let numbers = rows.indices.compactMap { index -> (Int, PhoneLayout.NumberRow)? in
                guard let number = PhoneLayout.NumberRow(lines[index].text) else { return nil }
                return (index, number)
            }.sorted {
                if $0.1.backup != $1.1.backup { return !$0.1.backup }
                return rows[$0.0].box.midY < rows[$1.0].box.midY
            }
            if let (index, number) = numbers.first {
                let row = rows[index]
                guard !number.complete,
                      row.width / row.height < CGFloat(row.digits.count) * 0.55,
                      let revised = await reread(image, polygon: row.result.polygon, stretch: true),
                      revised.confidence >= 0.93,
                      let result = PhoneLayout.NumberRow(revised.text), number.accepts(result) else { return lines }
                var updated = lines
                updated[index] = ScanLine(revised.text, confidence: Double(revised.confidence), box: row.box,
                    characterConfidences: revised.characterConfidences, characterPositions: revised.characterPositions)
                metrics["numberRecovered"] = 1
                return updated
            }
        }
        let wide = rows.indices.filter { (9...15).contains(rows[$0].digits.count) && rows[$0].digits.first == "1" }
        if !wide.isEmpty {
            guard wide.count == 1, let index = wide.first, rows[index].compressed,
                  let revised = await reread(image, polygon: rows[index].result.polygon, stretch: true),
                  rows[index].accepts(revised) else { return lines }
            var updated = lines
            updated[index] = ScanLine(revised.text, confidence: min(lines[index].confidence, Double(revised.confidence)), box: lines[index].box,
                characterConfidences: revised.characterConfidences, characterPositions: revised.characterPositions)
            return updated
        }

        guard settings.phoneLineBreaks ?? settings.lineBreaks else { return lines }
        let tails = rows.indices.filter {
            let r = rows[$0]
            return (0.08...0.45).contains(abs(r.slope)) && r.result.confidence >= 0.85 &&
                r.result.text.range(of: #"^\s*[0-9]{1,8}(?:转|分机|[-_,， ]+)[0-9]{3,4}\s*$"#, options: .regularExpression) != nil
        }
        guard tails.count == 1, let index = tails.first else { return lines }
        let tail = rows[index]
        let origin = tail.box.midX
        let tailLine = tail.aligned(lines[index], origin: origin)
        let preceding = rows.indices.filter { i in
            let r = rows[i]
            return i != index && r.box.midY < tail.box.midY && tail.box.midY - r.box.midY < 1.6 * tail.height &&
                abs(r.box.minX - tail.box.minX) < tail.height && r.digits.count >= 3
        }
        var updated = lines
        if let i = preceding.max(by: { rows[$0].box.midY < rows[$1].box.midY }) {
            let head = rows[i]
            guard head.digits.first == "1", abs(head.slope-tail.slope) < 0.10,
                  head.width > head.height * 2 else { return lines }
            updated[i] = head.aligned(lines[i], origin: origin)
        } else {
            // 上一行可能只检出了标签。只允许复读结果完整包含该标签，不跨过数字、掩码或其它字段。
            let overlaps = rows.indices.filter {
                let box = rows[$0].box
                return box.midY < tail.box.midY && tail.box.midY - box.midY < tail.height && box.intersects(tail.box)
            }
            guard settings.extensionLineBreaks ?? settings.lineBreaks, overlaps.count <= 1,
                  overlaps.allSatisfy({ rows[$0].digits.isEmpty }),
                  let recovered = await recoverHead(image, tail: tail) else { return lines }
            if let i = overlaps.first {
                guard recovered.text.hasPrefix(lines[i].text) else { return lines }
                updated[i] = recovered
            } else {
                updated.append(recovered)
            }
        }
        updated[index] = tailLine
        // 复用原解析器的字段边界、掩码和位数校验，不把零散数字直接拼成号码。
        let parsed = ScanImageAnalysis.analyze(updated, image: image, lineBreaks: settings.lineBreaks,
            phoneLineBreaks: settings.phoneLineBreaks, extensionLineBreaks: settings.extensionLineBreaks)
        guard parsed.candidates.contains(where: { $0.kind == .virtual && $0.box.intersects(tailLine.box) }) else { return lines }
        metrics["alignedRows"] = 2
        return updated
    }

    private func recoverHead(_ image: CGImage, tail: Row) async -> ScanLine? {
        let p = tail.result.polygon
        let h = tail.height
        let x = CGFloat(p[0][0]) + h * tail.slope * 0.68
        let y = CGFloat(p[0][1]) - h * 0.68
        let width = min(tail.width * 1.7, CGFloat(image.width) - x)
        let rightY = y + width * tail.slope
        let dx = h * tail.slope
        let pts: [[CGFloat]] = [[x,y],[x+width,rightY],[x+width-dx,rightY+h],[x-dx,y+h]]
        guard width > tail.width, pts.allSatisfy({ $0[0] >= 0 && $0[0] <= CGFloat(image.width) && $0[1] >= 0 && $0[1] <= CGFloat(image.height) }),
              let head = await reread(image, polygon: pts.map { $0.map { Int32($0) } }, stretch: false),
              head.confidence >= 0.88,
              head.text.range(of: #"^[^\d*＊×^]*1[3-9][0-9]{1,8}$"#, options: .regularExpression) != nil,
              let suffix = tail.result.text.split(whereSeparator: { !$0.isNumber }).first,
              head.text.filter({ $0.isNumber }).count + suffix.count == 11 else { return nil }
        return ScanLine(head.text, confidence: Double(head.confidence),
                        box: CGRect(x: x, y: tail.box.midY - 1.18*h, width: width, height: h),
                        characterConfidences: head.characterConfidences, characterPositions: head.characterPositions)
    }

    private func reread(_ image: CGImage, polygon: [[Int32]], stretch: Bool) async -> RecognitionEngineResult? {
        guard ProcessInfo.processInfo.thermalState.rawValue <= ProcessInfo.ThermalState.fair.rawValue,
              !Task.isCancelled else { return nil }
        let start = ProcessInfo.processInfo.systemUptime
        metrics["lineRetryCount"] = 1
        defer { metrics["lineRetryMs"] = (ProcessInfo.processInfo.systemUptime - start) * 1000 }
        guard var crop = try? QuadTextCrop.crop(image, polygon: polygon) else { return nil }
        if stretch {
            guard crop.width <= 2048, crop.height <= 1024,
                  let ctx = CGContext(data: nil, width: crop.width * 2, height: crop.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
            guard let stretched = ctx.makeImage() else { return nil }
            crop = stretched
        }
        return try? await runtime.recognizeLine(crop)
    }

    func release() { Task { await runtime.release() } }
}

private actor ONNXRuntime {
    private var engine: OCREngine?
    private var running = false
    private var releaseRequested = false
    func run(_ image: CGImage) async throws -> (output: OCRRunResult, modelLoadMs: Double, coldStart: Bool) {
        guard !running else { throw NSError(domain: "SmartScanner.Busy", code: 1) }
        running = true
        defer { running = false; if releaseRequested { engine = nil; releaseRequested = false } }
        let coldStart = engine == nil
        let loadStart = ProcessInfo.processInfo.systemUptime * 1000
        if engine == nil {
            try Self.verifyModels()
            let manager = ORTSessionManager()
            try await manager.loadModels()
            engine = try OCREngine(sessionManager: manager)
        }
        let loadMs = coldStart ? ProcessInfo.processInfo.systemUptime * 1000 - loadStart : 0
        var params = OCRRuntimeParams.noOverrides
        params.textDetLimitSideLen = 640; params.textDetLimitType = "max"
        params.textRecBatchSize = 1; params.textRecScoreThresh = 0.5
        return (try await engine!.run(image, params: params), loadMs, coldStart)
    }
    func recognizeLine(_ image: CGImage) async throws -> RecognitionEngineResult? {
        guard !running, let engine else { return nil }
        running = true
        defer { running = false; if releaseRequested { self.engine = nil; releaseRequested = false } }
        return try await engine.recognizeLine(image)
    }

    func release() { if running { releaseRequested = true } else { engine = nil } }
    private static func verifyModels() throws {
        let det = try ModelConfig.detection(); let rec = try ModelConfig.recognition()
        let root = URL(fileURLWithPath: det.modelPath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let manifest = try JSONDecoder().decode([String:String].self, from: Data(contentsOf: root.appendingPathComponent("model-manifest.json")))
        for path in [det.modelPath, det.configPath, rec.modelPath, rec.configPath] {
            let url = URL(fileURLWithPath: path)
            let key = "Models/"+url.deletingLastPathComponent().lastPathComponent+"/"+url.lastPathComponent
            let hash = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
            guard manifest[key] == hash else { throw NSError(domain: "SmartScanner.ModelIntegrity", code: 1) }
        }
    }
}
