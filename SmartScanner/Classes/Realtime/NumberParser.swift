import Foundation
import CoreGraphics

/// Candidate-local scores; mixed-context lines, corrected digits and merged lines cannot direct-confirm.
public enum NumberParser {
    // NSCache is thread safe. Reusing compiled expressions keeps ordinary frames
    // off the much more expensive regular-expression compilation path.
    private static let expressions: NSCache<NSString, NSRegularExpression> = {
        let cache = NSCache<NSString, NSRegularExpression>(); cache.countLimit = 64; return cache
    }()
    private static let phone = #"1[3-9][0-9](?:[ -]?[0-9]{4}){2}"#
    private static let extensionWord = #"(?:车?[转专]|ext\.?|分机|[$#*,，;；.。:：/／|｜·•~〜_-])"#
    private static let extensionSeparator = #"(?:\s*"# + extensionWord + #"\s*|[ \t]+|(?=[0-9]))"#
    private static func matches(_ pattern: String, _ text: String) -> [NSTextCheckingResult] {
        let key = pattern as NSString
        let expression: NSRegularExpression
        if let cached = expressions.object(forKey:key) { expression=cached }
        else {
            guard let compiled=try? NSRegularExpression(pattern:pattern,options:[.caseInsensitive]) else { return [] }
            expressions.setObject(compiled,forKey:key); expression=compiled
        }
        return expression.matches(in:text,range:NSRange(text.startIndex...,in:text))
    }
    private static func part(_ match: NSTextCheckingResult, _ group: Int, _ text: String) -> String {
        guard let range = Range(match.range(at: group), in: text) else { return "" }; return String(text[range])
    }
    private static func digits(_ text: String) -> String { text.filter { $0 >= "0" && $0 <= "9" } }
    // Normalize before voting so OCR variations in the mask share one key.
    private static func privacyValue(prefix: String, tail: String) -> String {
        let visible = prefix.isEmpty ? "1" : prefix
        return visible + String(repeating: "*", count: 7 - visible.count) + tail
    }
    // Only a number the caller accepts can take priority over a masked row.
    // Work on individual OCR lines, never on concatenated rows or corrected digits.
    static func recoveringPrivacy(_ input: ScanObservation, kinds: Set<ScanKind>) -> ScanObservation {
        guard kinds.contains(.privacy), !input.sourceLines.isEmpty, input.sourceLines.count <= 64,
              !input.candidates.contains(where: { !$0.kind.isCode && kinds.contains($0.kind) }) else { return input }
        var fields = input.fields
        var candidates = input.candidates
        for line in input.sourceLines {
            let raw = line.text
            guard raw.utf16.count <= 128, raw.contains(where: { $0.isNumber }), !raw.contains(where: { $0.isNewline }),
                  !input.clippedBoxes.contains(where: { line.box.contains($0) }),
                  let m = matches(#"^([^\d\r\n]*?)(1(?:[3-9][0-9]?)?)?([*＊xX×•·^_斗米关大美长女本水冰#$+][^\d\s]{1,5}[*＊xX×•·^_斗米关大美长女本水冰#$+])([0-9]{4})(?:[\s（(，,；;][^\d\r\n]*)?$"#, raw).first else { continue }
            let before = part(m, 1, raw), prefix = part(m, 2, raw)
            let body = part(m, 3, raw), tail = part(m, 4, raw)
            guard matches(#"(?:[a-z]|地址|单号|金额|合计|实付)[：:\s]*$"#, before).isEmpty,
                  !prefix.isEmpty || before.isEmpty || before.last.map({ " ：:\t".contains($0) }) == true else { continue }
            let marks = "*＊xX×•·^"
            let strong = body.contains { marks.contains($0) } &&
                body.allSatisfy { "*＊xX×•·^_斗米关大美长女本水#$+".contains($0) }
            if !strong {
                // A real star among misread stars is positive evidence too. Allow
                // one interior substitution only within a dense repeated mask.
                let glyphs = body.filter { "斗米关大美长女本水冰".contains($0) || marks.contains($0) }
                let minimum = prefix.isEmpty ? 5 : 4
                guard glyphs.count >= minimum, glyphs.count > Set(glyphs).count,
                      body.count - glyphs.count <= 1,
                      body.allSatisfy({ $0.isLetter || marks.contains($0) }) else { continue }
            }
            guard !fields.contains(where: { $0.anchor != line.box && $0.box.contains(line.box) }) else { continue }
            let indices = fields.indices.filter { fields[$0].anchor == line.box }
            guard indices.count <= 1 else { continue }
            if let index = indices.first {
                let old = fields[index]
                guard old.candidates.isEmpty, old.risks.isEmpty || old.risks == [.privacy],
                      old.baseHint.isEmpty || old.baseHint == prefix || old.baseHint == prefix + tail else { continue }
                fields.remove(at: index)
            }
            let scores = zip(raw, line.characterConfidences).filter { $0.0.isNumber }.map { $0.1 }
            let score = scores.count == prefix.count + 4 ? min(line.confidence, scores.reduce(0,+) / Double(scores.count)) : line.confidence
            let candidate = ScanCandidate(kind: .privacy, value: privacyValue(prefix: prefix, tail: tail),
                                          confidence: score, direct: false, box: line.box)
            var field = ScanField(anchor: line.box, box: line.box, candidates: [candidate], baseHint: prefix, privacyOnly: true)
            field.recoveredMask = !strong
            fields.append(field)
            candidates.append(candidate)
        }
        guard candidates.count != input.candidates.count else { return input }
        var result = ScanObservation(candidates: candidates, extensionBases: input.extensionBases, sceneChanged: input.sceneChanged,
                                     fields: fields, sourceLines: input.sourceLines, imageBounds: input.imageBounds, clippedBoxes: input.clippedBoxes)
        result.layoutMetrics = input.layoutMetrics
        result.layoutMetrics["layoutCandidateCount"] = Double(candidates.filter { !$0.kind.isCode }.count)
        result.layoutMetrics["targetCount"] = Double(fields.count)
        result.layoutMetrics["layoutReasonCode"] = 0
        return result
    }
    private static func allowed(_ match: NSTextCheckingResult, _ text: String, trailingBoundary: Bool = true) -> Bool {
        let ns = text as NSString
        let before = ns.substring(to: match.range.location)
        let after = ns.substring(from: NSMaxRange(match.range))
        if before.last?.isNumber == true || (trailingBoundary && after.first?.isNumber == true) { return false }
        return !matches(#"(?:YT|ZT|ST|JD|SF|TT|JT|DPK)\s*$"#, before).isEmpty ? false : true
    }
    static func lexicalExtract(_ lines: [ScanLine], lineBreaks: Bool = false) -> ScanObservation {
        var candidates: [ScanCandidate] = []; var hints = Set<String>()
        func parse(_ line: ScanLine, merged: Bool) {
            var text = line.text.replacingOccurrences(of: "－", with: "-").replacingOccurrences(of: "　", with: " ")
            let original = text
            // Corrections are limited to an otherwise numeric token of phone-like length.
            for match in matches(#"[0-9OoIlBS]{11,15}"#, text).reversed() {
                let token = part(match, 0, text)
                guard token.filter({ $0.isNumber }).count >= 8, let range = Range(match.range, in: text) else { continue }
                let fixed = token.replacingOccurrences(of: "O", with: "0").replacingOccurrences(of: "o", with: "0").replacingOccurrences(of: "I", with: "1").replacingOccurrences(of: "l", with: "1").replacingOccurrences(of: "B", with: "8").replacingOccurrences(of: "S", with: "5")
                text.replaceSubrange(range, with: fixed)
            }
            let corrected = text != original
            func append(_ kind: ScanKind, _ value: String, _ m: NSTextCheckingResult) {
                let only = text.trimmingCharacters(in: .whitespacesAndNewlines) == part(m, 0, text).trimmingCharacters(in: .whitespacesAndNewlines)
                candidates.append(ScanCandidate(kind: kind, value: value, confidence: line.confidence, direct: only && !merged && !corrected, box: line.box))
            }
            for m in matches("("+phone+")"+extensionSeparator+"([0-9]{3,4})(?![0-9])", text) where allowed(m, text) {
                let base = digits(part(m, 1, text)); append(.virtual, base+"转"+part(m, 2, text), m); candidates.append(ScanCandidate(kind: .phone, value: base, confidence: line.confidence, direct: false, box: line.box)); hints.insert(base)
            }
            for m in matches("("+phone+")(?:\\s*"+extensionWord+"|[ \\t]+[0-9]{1,4}(?![0-9]))", text) where allowed(m, text, trailingBoundary: false) { hints.insert(digits(part(m, 1, text))) }
            for m in matches(phone, text) where allowed(m, text) { append(.phone, digits(part(m, 0, text)), m) }
            for m in matches(#"(?:1[3-9][0-9][*＊xX×•·]{3,7}[0-9]{4}|1[*＊xX×•·]{6}[0-9]{4})"#, text) where allowed(m, text) {
                let raw = part(m, 0, text)
                let value = privacyValue(prefix: String(raw.prefix(while: { $0.isNumber })), tail: String(raw.suffix(4)))
                append(.privacy, value, m)
            }
        }
        for line in lines { parse(line, merged: false) }
        if lineBreaks && lines.count > 1 {
            let sorted = lines.sorted { $0.box.minY < $1.box.minY }
            for i in 0..<(sorted.count-1) {
                let a = sorted[i], b = sorted[i+1]
                guard !a.box.isEmpty, !b.box.isEmpty, b.box.minY-a.box.maxY < max(a.box.height,b.box.height)*1.5,
                      abs(a.box.minX-b.box.minX) < max(a.box.width,b.box.width)*0.5,
                      (a.text+b.text).count <= 24,
                      matches(#"^[0-9\s*转专车ext分机#,，:：;；-]+$"#, a.text+b.text).count == 1 else { continue }
                parse(ScanLine(a.text+b.text, confidence: min(a.confidence,b.confidence), box: a.box.union(b.box)), merged: true)
            }
        }
        return ScanObservation(candidates: candidates, extensionBases: hints)
    }
}

public extension NumberParser {
    /// Parse fields before joining digits. Privacy guards are independent of output kinds.
    static func extract(_ lines:[ScanLine], lineBreaks:Bool = false, imageBounds:CGRect = .zero, clippedBoxes:[CGRect] = [], verticalClippedBoxes:[CGRect] = [], phoneLineBreaks:Bool? = nil, extensionLineBreaks:Bool? = nil) -> ScanObservation {
        let started=ProcessInfo.processInfo.systemUptime
        var connections=0,paths=0,budgetExceeded=false
        var associationMs=0.0,strongConnections=0,weakConnections=0,invalidMain=false
        var outsideNeighborhood=0,fieldBoundaries=0
        let joinPhone=phoneLineBreaks ?? lineBreaks, joinExtension=extensionLineBreaks ?? lineBreaks
        var effectiveClips=clippedBoxes
        struct Row { var text:String; var box:CGRect; var confidence:Double; var split:Bool; var partitionSource:Int?=nil; var partitionIndex:Int?=nil }
        func re(_ p:String,_ s:String)->[NSTextCheckingResult] { matches(p,s) }
        func text(_ m:NSTextCheckingResult,_ n:Int,_ s:String)->String { part(m,n,s) }
        func normalize(_ raw:String)->String {
            var s=raw.replacingOccurrences(of:"－",with:"-").replacingOccurrences(of:"　",with:" ")
            for m in re(#"[0-9OoIlBS]{8,16}"#,s).reversed() {
                let v=text(m,0,s)
                guard digits(v).count>=7,let range=Range(m.range,in:s) else { continue }
                s.replaceSubrange(range,with:v.replacingOccurrences(of:"O",with:"0").replacingOccurrences(of:"o",with:"0").replacingOccurrences(of:"I",with:"1").replacingOccurrences(of:"l",with:"1").replacingOccurrences(of:"B",with:"8").replacingOccurrences(of:"S",with:"5"))
            }
            return s
        }
        let labelPattern = #"^\s*(?:(?:顾客|客户)(?:号码|电话|手机(?:号码)?)|手机(?:号码)?|虚拟(?:号码|号)?|备用(?:号码|号)?|电话|联系(?:电话)?|话|机号码|机号)[：:\s]*"#
        func labeled(_ s:String)->Bool { !re(labelPattern,s).isEmpty }
        func payload(_ s:String)->String {
            var v=normalize(s)
            if let m=re(labelPattern,v).first,let r=Range(m.range,in:v) { v.removeSubrange(r) }
            v=v.trimmingCharacters(in:.whitespacesAndNewlines)
            // An unknown title is not a prerequisite for a numeric field. Preserve
            // courier prefixes and masks; only remove a non-numeric title before a token.
            if !v.isEmpty, v.first?.isNumber != true,
               re(#"^(?:YT|ZT|ST|JD|SF|TT|JT|DPK)\s*"#,v).isEmpty,
               let m=re(#"1(?=[0-9\s-]|$)"#,v).first,let r=Range(m.range,in:v),
               !v[..<r.lowerBound].contains(where:{ $0.isNumber || "*＊×•·^".contains($0) }),
               !v[..<r.lowerBound].trimmingCharacters(in:.whitespacesAndNewlines).allSatisfy({ "xX_:-：".contains($0) }) {
                v=String(v[r.lowerBound...])
            }
            return v
        }
        func mask(_ s:String)->(String,String,Bool)? {
            guard let m=re(#"^([0-9]{0,3})([^0-9\s]+)([0-9]{0,4})$"#,s).first else { return nil }
            let prefix=text(m,1,s),body=text(m,2,s),tail=text(m,3,s)
            let strong=body.contains { "*＊xX×•·^".contains($0) }
            let weak=Set("*＊xX×•·^_斗米关大美长女本水#+$okatOKAT")
            // Asterisks in a masked name do not make the whole line a phone mask.
            guard body.allSatisfy({ weak.contains($0) || (!$0.isLetter && !$0.isNumber && !$0.isWhitespace) }) else { return nil }
            return (prefix,tail,strong)
        }
        func extensionTail(_ s:String)->Bool {
            !re(#"^\s*(?:(?:车?[转专]|分机|ext\.?)[：:\s]*[0-9]{0,4}|[^0-9\s]{0,1}\s*[0-9]{1,4}|[^\p{L}0-9\s]{1,4})\s*$"#,s).isEmpty
        }
        // 普通文字边界不依赖收据关键词；转接词和掩码不能被丢弃。
        func contextSuffix(_ s:String)->Bool {
            let head=String(s.prefix { !$0.isNumber }).trimmingCharacters(in:.whitespacesAndNewlines)
            guard !head.isEmpty,!head.contains(where:{ "*＊xX×•·^".contains($0) }),!head.allSatisfy({ "斗米关大美长女本水#+$okatOKAT_".contains($0) }),re(#"转|专|分机|ext"#,head).isEmpty else { return false }
            return head.contains(where: { $0.isLetter })
        }
        func startsNumber(_ s:String)->Bool { !re(#"^1(?:[ -]*[3-9](?:[ -]*[0-9]|$)|$)"#,s).isEmpty }
        func address(_ s:String)->Bool { !re(#"^\s*(?:地址|姓名|实付|原价|商品|备注)[：:\s]"#,s).isEmpty }
        func adjacent(_ a:Row,_ b:Row)->Bool {
            guard !a.box.isEmpty,!b.box.isEmpty else { return false }
            let h=max(a.box.height,b.box.height),ratio=a.box.height/max(1,b.box.height)
            return b.box.midY-a.box.midY>=min(a.box.height,b.box.height)*0.35 && b.box.minY-a.box.maxY<=h*2 && ratio>=0.5 && ratio<=2.0 &&
                (a.box.intersects(CGRect(x:b.box.minX,y:a.box.minY,width:b.box.width,height:a.box.height)) || abs(a.box.minX-b.box.minX)<=h*2)
        }
        // Preserve separately readable numbers instead of flattening their row.
        var rows:[Row]=[]
        // Multiple independent numbers in one OCR box remain separate fields.
        // Retain the original box; do not invent precise character coordinates.
        let sourceLines=lines.enumerated().flatMap { source,line -> [ScanLine] in
            let raw=line.text as NSString
            let found=matches(phone,line.text).filter { match in
                let before=raw.substring(to:match.range.location),after=raw.substring(from:NSMaxRange(match.range))
                return before.last?.isNumber != true && after.first?.isNumber != true
            }
            guard let firstMatch=found.first else { return [line] }
            let prefix=raw.substring(to:firstMatch.range.location)
            let separatePrefix=prefix.contains(where:{$0.isNumber || "*＊xX×•·^".contains($0)})
            guard found.count>1 || separatePrefix else { return [line] }
            var pieces:[String]=separatePrefix ? [prefix] : []
            for index in found.indices {
                let begin=index==0 && !separatePrefix ? 0 : found[index].range.location
                let end=index+1<found.count ? found[index+1].range.location : raw.length
                pieces.append(raw.substring(with:NSRange(location:begin,length:end-begin)))
            }
            return pieces.enumerated().map { index,value in
                var part=ScanLine(value.trimmingCharacters(in:.whitespacesAndNewlines),confidence:line.confidence,box:line.box)
                part.partitionSource=source;part.partitionIndex=index;return part
            }
        }
        // Reserve quota for independently readable fields before incidental text.
        // Restore reading order afterwards, so quota does not change association.
        var selectedLines=sourceLines
        if sourceLines.count>64 {
            let prioritized=sourceLines.enumerated().map { (offset:$0.offset,element:$0.element,complete:!lexicalExtract([$0.element]).candidates.isEmpty) }.sorted { a,b in
                if a.complete != b.complete { return a.complete }
                if a.element.box.minY != b.element.box.minY { return a.element.box.minY<b.element.box.minY }
                if a.element.box.minX != b.element.box.minX { return a.element.box.minX<b.element.box.minX }
                return a.offset<b.offset
            }
            selectedLines=prioritized.prefix(64).map { $0.element }
        }
        selectedLines.sort { a,b in a.box.minY == b.box.minY ? a.box.minX<b.box.minX : a.box.minY<b.box.minY }
        budgetExceeded=sourceLines.count>64
        for line in selectedLines {
            let index=rows.indices.filter { index in
                let row=rows[index],a=row.box,b=line.box
                if let source=row.partitionSource,source==line.partitionSource,row.partitionIndex != line.partitionIndex { return false }
                guard !a.isEmpty,!b.isEmpty else { return false }
                if !lexicalExtract([ScanLine(payload(row.text),confidence:row.confidence)]).candidates.isEmpty && !lexicalExtract([ScanLine(payload(line.text),confidence:line.confidence)]).candidates.isEmpty { return false }
                let left=b.minX<a.minX
                let gap=left ? a.minX-b.maxX : b.minX-a.maxX
                return min(a.maxY,b.maxY)-max(a.minY,b.minY)>=min(a.height,b.height)*0.6 &&
                    abs(a.midY-b.midY)<=min(a.height,b.height)*0.5 && a.height/b.height>=0.67 && a.height/b.height<=1.5 &&
                    gap >= -min(a.height,b.height)*0.35 && gap<=max(a.height,b.height)*3 &&
                    (left ? (!labeled(row.text) && !address(row.text)) : (!labeled(line.text) && !address(line.text)))
            }.min { abs(rows[$0].box.midY-line.box.midY)<abs(rows[$1].box.midY-line.box.midY) }
            if let index=index {
                let old=rows[index],left=line.box.minX<old.box.minX
                rows[index]=Row(text:left ? line.text+" "+old.text : old.text+" "+line.text,box:old.box.union(line.box),confidence:min(old.confidence,line.confidence),split:true)
            } else { rows.append(Row(text:line.text,box:line.box,confidence:line.confidence,split:line.partitionSource != nil,partitionSource:line.partitionSource,partitionIndex:line.partitionIndex)) }
        }
        rows.sort { $0.box.minY == $1.box.minY ? $0.box.minX<$1.box.minX : $0.box.minY<$1.box.minY }
        let extractMs=(ProcessInfo.processInfo.systemUptime-started)*1000
        var fields:[ScanField]=[]; var all:[ScanCandidate]=[]; var hints=Set<String>()
        // Only the exact missing main digits followed by a separator and an
        // extension can override the weak mask classification of a short row.
        func completesMain(_ value:String, missing:Int) -> Bool {
            guard joinPhone, (1...10).contains(missing), value.count <= 24,
                  let m=re(#"^([0-9]{1,10})\s*[_~〜,，.-]\s*[0-9]{3,4}$"#,value).first else { return false }
            let prefix=text(m,1,value)
            return prefix.count == missing && !(missing == 3 && startsNumber(prefix))
        }
        // Without a visible boundary, require the next row to corroborate the split.
        func sharedRow(_ value:String, missing:Int, index:Int) -> (String,String)? {
            guard joinPhone, (1...10).contains(missing), value.count <= 40,
                  value.count >= missing+6, value.prefix(missing).allSatisfy({ $0.isNumber }) else { return nil }
            let rest=String(value.dropFirst(missing))
            guard let m=re(#"^\s*(?:转|分机|ext\.?|[_~〜,，.-])?\s*([0-9]{3,4})(\s*[;；,，/|]?\s*)(1[3-9][0-9]{1,8})$"#,rest).first,
                  let range=Range(m.range(at:1),in:rest) else { return nil }
            let right=text(m,3,rest)
            if text(m,2,rest).isEmpty {
                guard index+1<rows.count, adjacent(rows[index],rows[index+1]),
                      completesMain(rows[index+1].text,missing:11-right.count) else { return nil }
            }
            return (String(value.prefix(missing))+String(rest[..<range.upperBound]),right)
        }
        var sharedStart:Int?
        var i=0
        while i<rows.count {
            let beginsShared=sharedStart
            sharedStart=nil
            var sharedEnd:(row:Int,x:CGFloat)?
            var first=rows[i]
            // The upper main number can be outside the viewfinder. Recover
            // only a delimited second prefix confirmed by the row below.
            if joinPhone, i+1<rows.count, first.text.count<=40,
               first.text.contains(where: { ";；,，/|".contains($0) }),
               let m=re(#"^[0-9]{1,10}\s*(?:转|分机|ext\.?|[_~〜,，.-])\s*[0-9]{3,4}\s*[;；,，/|]\s*(1[3-9][0-9]{1,8})$"#,first.text).first,
               adjacent(first,rows[i+1]) {
                let right=text(m,1,first.text)
                if completesMain(rows[i+1].text,missing:11-right.count) {
                    first.text=right
                    first.split=true
                }
            }
            var group=[first]; let firstPayload=payload(first.text)
            if address(first.text) { i+=1;continue }
            let firstMask=mask(firstPayload)
            let legacy=lexicalExtract([ScanLine(firstPayload,confidence:first.confidence,box:first.box)]).candidates
            guard firstMask != nil || startsNumber(firstPayload) || !legacy.isEmpty else { i+=1;continue }
            paths+=1
            var associationLimited=false
            var j=i+1
            let hasContext = legacy.contains { $0.kind == .phone } && firstPayload.contains(where: { $0.isLetter }) && re(#"转|专|分机|ext"#,firstPayload).isEmpty
            if (joinPhone || joinExtension) && !hasContext && firstMask == nil {
                let searchStarted=ProcessInfo.processInfo.systemUptime
                while j<rows.count {
                    if connections>=128 || paths>64 || associationMs+(ProcessInfo.processInfo.systemUptime-searchStarted)*1000>4 { budgetExceeded=true;associationLimited=true;break }
                    connections+=1
                    let next=rows[j];let p=payload(next.text)
                    // A failed path must not consume a separately readable next field.
                    let independent=lexicalExtract([ScanLine(p,confidence:next.confidence)]).candidates.contains { $0.kind == .phone || $0.kind == .virtual }
                    if independent { fieldBoundaries+=1;break }
                    guard adjacent(group.last!,next) else { outsideNeighborhood+=1;break }
                    guard !labeled(next.text),!address(next.text) else { fieldBoundaries+=1;break }
                    let consumed=digits(group.map { payload($0.text) }.joined()).count
                    if mask(p) != nil && !completesMain(p,missing:11-consumed) { fieldBoundaries+=1;break }
                    // Competing continuation fragments in the same row must not
                    // be resolved by OCR iteration order.
                    if j+1<rows.count {
                        let other=rows[j+1],otherPayload=payload(other.text)
                        if abs(other.box.midY-next.box.midY)<=min(other.box.height,next.box.height)*0.35,
                           adjacent(group.last!,other),!digits(p).isEmpty,!digits(otherPayload).isEmpty,
                           !labeled(other.text),!address(other.text),mask(otherPayload)==nil {
                            associationLimited=true;break
                        }
                    }
                    if let (left,right)=sharedRow(p,missing:11-consumed,index:j) {
                        let fraction=CGFloat(left.count)/CGFloat(p.count)
                        sharedEnd=(j,next.box.minX+next.box.width*fraction)
                        sharedStart=j
                        group.append(Row(text:left,box:next.box,confidence:next.confidence,split:true))
                        rows[j]=Row(text:right,box:next.box,confidence:next.confidence,split:true)
                        break
                    }
                    // At most one standalone marker; path size is bounded by 15
                    // actual digits, rather than a fixed number of printed rows.
                    if digits(p).isEmpty && (consumed<11 || !joinExtension || group.contains(where:{digits(payload($0.text)).isEmpty})) { break }
                    let simple = p.filter { !$0.isNumber && !$0.isWhitespace }.count<=6
                    guard simple else { break }
                    if consumed<11 { guard joinPhone else { break } }
                    else {
                        guard joinExtension else { break }
                        if consumed==11 && re(#"转|专|分机|ext"#,firstPayload+p).isEmpty && !first.text.contains("虚拟") && !first.text.contains("备用") {
                            let previous=group.last!,h=max(previous.box.height,next.box.height)
                            let strong = payload(previous.text)==normalize(previous.text).trimmingCharacters(in:.whitespacesAndNewlines) && !previous.box.isEmpty && !next.box.isEmpty && next.box.minY-previous.box.maxY<=h && abs(previous.box.minX-next.box.minX)<=h && re(#"^[0-9]{1,4}$"#,p).count==1
                            if !strong { break }
                        }
                        let previous=group.last!,height=max(previous.box.height,next.box.height)
                        // payload 会剥离“短信发至”等前缀。补第四位分机时，原行必须只有一位数字。
                        let lastExtensionDigit = consumed == 14 && next.confidence >= 0.50 &&
                            next.text.trimmingCharacters(in: .whitespacesAndNewlines) == p &&
                            !re(#"^[0-9]$"#, p).isEmpty && next.box.minY - previous.box.maxY <= height &&
                            abs(next.box.minX - previous.box.minX) <= height
                        guard (consumed<14 || lastExtensionDigit),!p.isEmpty,extensionTail(p) else { break }
                    }
                    let previous=group.last!,h=max(previous.box.height,next.box.height)
                    if next.box.minY-previous.box.maxY<=h && abs(next.box.minX-previous.box.minX)<=h { strongConnections+=1 } else { weakConnections+=1 }
                    group.append(next);j+=1
                    if digits(group.map{payload($0.text)}.joined()).count>=15 { break }
                }
                associationMs+=(ProcessInfo.processInfo.systemUptime-searchStarted)*1000
            }
            i=j
            let combined=group.map { payload($0.text) }.joined(separator:" ")
            let compact=combined.filter { !$0.isWhitespace }
            let box=group.dropFirst().reduce(first.box) { $0.union($1.box) }
            let score=group.map(\.confidence).min() ?? 0
            var candidates:[ScanCandidate]=[];var risks=Set<FieldRisk>()
            var base="";var privacyOnly=false
            let isClipped=clippedBoxes.contains { clipped in group.contains { $0.box.contains(clipped) } }
            let margin=max(2,min(6,first.box.height*0.05))
            let interior = !imageBounds.isEmpty && box.minX>imageBounds.minX+margin && box.maxX<imageBounds.maxX-margin && box.minY>imageBounds.minY+margin && box.maxY<imageBounds.maxY-margin
            func emit(_ kind:ScanKind,_ value:String,_ direct:Bool=false) {
                var digitScore=score;var safeDirect=direct && !associationLimited
                if group.count==1,!first.split,let source=lines.first(where:{$0.box==first.box && $0.text==first.text}),source.characterConfidences.count==source.text.count {
                    let scores=zip(source.text,source.characterConfidences).filter{$0.0 >= "0" && $0.0 <= "9"}.map{$0.1}
                    // The fallback leading 1 has no OCR confidence. Score only observed digits.
                    let numberScores = kind == .privacy ? Array(scores.suffix(base.count + 4)) :
                        Array(scores.prefix(value.filter { $0 >= "0" && $0 <= "9" }.count))
                    if !numberScores.isEmpty { digitScore=min(score,numberScores.reduce(0,+)/Double(numberScores.count));safeDirect=safeDirect && (numberScores.min() ?? 0)>=0.90 }
                }
                candidates.append(ScanCandidate(kind:kind,value:value,confidence:digitScore,direct:safeDirect,box:box))
            }
            if let masked=mask(compact) {
                privacyOnly=true
                let (prefix,tail,strong)=masked
                base=prefix
                if strong && tail.count==4 {
                    if matches(#"^1(?:[3-9][0-9]?)?$"#, prefix).isEmpty { base = "" }
                    emit(.privacy,privacyValue(prefix:base,tail:tail))
                } else { risks.insert(.privacy) }
            } else {
                // Use original lexical boundaries for contextual lines and reject courier IDs.
                var numeric=combined
                if !startsNumber(numeric),let c=legacy.first(where:{$0.kind == .phone || $0.kind == .virtual}) {
                    base=String(c.value.prefix(11));candidates=legacy.map { ScanCandidate(kind:$0.kind,value:$0.value,confidence:$0.confidence,direct:false,box:box) }
                    numeric=""
                }
                if startsNumber(numeric) {
                    let rawDigits=digits(numeric)
                    if rawDigits.count<11 { base=rawDigits }
                    else {
                        base=String(rawDigits.prefix(11))
                        // Find the boundary by digit position, never strip an arbitrary leading 4/5.
                        var seen=0;var boundary=numeric.endIndex
                        for index in numeric.indices where numeric[index].isNumber { seen+=1;if seen==11 { boundary=numeric.index(after:index);break } }
                        let mainPart=String(numeric[..<boundary]),rest=String(numeric[boundary...])
                        let body=mainPart.filter { !$0.isNumber }
                        let validMain = !re(#"^1[3-9][0-9]{9}$"#,base).isEmpty && body.allSatisfy { !$0.isLetter && "*＊×^".contains($0)==false }
                        if validMain {
                            let ext=digits(rest),gap=String(rest.prefix { !$0.isNumber })
                            let after=String(rest.dropFirst(gap.count))
                            let validGap = gap.filter { !$0.isWhitespace }.count<=4 && !gap.contains("地址") && !gap.contains("手机") && !(gap.filter { "*＊xX×•·".contains($0) }.count>1)
                            if validGap,let m=re(#"^([0-9]{3,4})(?![0-9])(.+)$"#,after).first,contextSuffix(text(m,2,after)),
                               !(gap.trimmingCharacters(in:.whitespaces).isEmpty && text(m,1,after).count==4 && (text(m,1,after).hasPrefix("4") || text(m,1,after).hasPrefix("5"))) {
                                emit(.virtual,base+"转"+text(m,1,after),false);hints.insert(base)
                            } else if contextSuffix(rest) && !(validGap && (3...4).contains(ext.count) && after.allSatisfy({ $0.isNumber || $0.isWhitespace })) {
                                emit(.phone,base,false)
                            } else if rest.isEmpty { emit(.phone,base,!re(#"^1[3-9][0-9]"#,numeric).isEmpty && group.count==1 && !first.split && normalize(first.text)==first.text && (first.text.trimmingCharacters(in:.whitespacesAndNewlines)==firstPayload || labeled(first.text))) }
                            else if ext.isEmpty && rest.allSatisfy({ $0.isWhitespace || "._-，,。:：/／|｜".contains($0) }) {
                                emit(.phone, base, false)
                            }
                            else if ext.isEmpty || ext.count<3 { risks.insert(.incompleteExtension); hints.insert(base) }
                            else if (3...4).contains(ext.count) && after.allSatisfy({ $0.isNumber || $0.isWhitespace }) && validGap {
                                do { emit(.virtual,base+"转"+ext,!(gap.trimmingCharacters(in:.whitespaces).isEmpty && ext.count==4 && (ext.hasPrefix("4") || ext.hasPrefix("5"))) && legacy.contains { $0.kind == .virtual && $0.value == base+"转"+ext && $0.direct } && group.count==1 && !first.split && normalize(first.text)==first.text && (first.text.trimmingCharacters(in:.whitespacesAndNewlines)==firstPayload || labeled(first.text)));hints.insert(base) }
                            } else { risks.insert(.ambiguous);if rawDigits.count>15 { invalidMain=true } }
                        } else { invalidMain=true }
                    }
                }
                // Preserve rejection of courier-prefixed and unrelated tokens.
                if !re(#"^(?:YT|ZT|ST|JD|SF|TT|JT|DPK)\s*"#,firstPayload).isEmpty { candidates=[];base="" }
            }
            // A virtual number supersedes its own main-phone alternative before risk
            // classification and field signatures, regardless of OCR label splitting.
            let virtualBases=Set(candidates.filter { $0.kind == .virtual }.map { String($0.value.prefix(11)) })
            var seenKeys=Set<String>()
            candidates=candidates.filter { !($0.kind == .phone && virtualBases.contains($0.value)) && seenKeys.insert($0.key).inserted }
            let verticalCuts=verticalClippedBoxes.filter { cut in group.contains { $0.box.contains(cut) } }
            let completePhone = candidates.count==1 && candidates[0].kind == .phone && risks.isEmpty
            let readableVirtual = candidates.count==1 && candidates[0].kind == .virtual && risks.isEmpty
            // 行级触边不能证明完整数字缺位；完整候选降为多帧，缺位片段仍阻断。
            if (isClipped || !verticalCuts.isEmpty) && completePhone {
                if isClipped { candidates=candidates.map { ScanCandidate(kind:$0.kind,value:$0.value,confidence:$0.confidence,direct:false,box:$0.box) } }
            } else if (isClipped && !readableVirtual) || (!verticalCuts.isEmpty && !readableVirtual) { risks.insert(.clipped);effectiveClips+=verticalCuts }
            // 独立的三四位数字既不是完整主号，也不应与上一行完整号码竞争目标。
            if candidates.isEmpty && risks.isEmpty && base.count<=4 && !labeled(first.text) { continue }
            if associationLimited && candidates.isEmpty && !base.isEmpty { risks.insert(.ambiguous) }
            if !candidates.isEmpty || !base.isEmpty || !risks.isEmpty {
                var field=ScanField(anchor:first.box,box:box,candidates:candidates,risks:risks,baseHint:base,interior:interior,privacyOnly:privacyOnly)
                if privacyOnly, group.count == 1, risks == [.privacy],
                   let weak = re(#"^(1(?:[3-9][0-9]?)?)?[斗米关大美长女本水]{2,7}([0-9]{4})$"#, compact).first {
                    field.uncertainPrivacyKey = "privacy:" + privacyValue(prefix: base, tail: text(weak, 2, compact))
                }
                field.sharedStart=beginsShared
                field.sharedEnd=sharedEnd
                if group.count==1 { field.partitionSource=first.partitionSource;field.partitionIndex=first.partitionIndex }
                fields.append(field);all+=candidates
            }
        }
        var result=ScanObservation(candidates:all,extensionBases:hints,fields:fields,sourceLines:lines,imageBounds:imageBounds,clippedBoxes:effectiveClips)
        let totalMs=(ProcessInfo.processInfo.systemUptime-started)*1000
        let reason:Int
        if budgetExceeded { reason=11 }
        else if fields.contains(where:{$0.risks.contains(.incompleteExtension)}) { reason=6 }
        else if all.isEmpty && fields.contains(where:{$0.privacyOnly}) { reason=2 }
        else if all.isEmpty && (invalidMain || fields.contains(where:{!$0.baseHint.isEmpty && $0.baseHint.count<11})) { reason=5 }
        else if fields.contains(where:{$0.risks.contains(.ambiguous)}) { reason=7 }
        else { reason=all.isEmpty ? 1 : 0 }
        result.layoutMetrics=["fragmentCount":Double(selectedLines.count),"connectionCount":Double(connections),"pathCount":Double(paths),"layoutCandidateCount":Double(all.count),"targetCount":Double(fields.count),"outsideNeighborhood":Double(outsideNeighborhood),"fieldBoundaryCount":Double(fieldBoundaries),"strongConnections":Double(strongConnections),"weakConnections":Double(weakConnections),"budgetExceeded":budgetExceeded ? 1:0,"layoutReasonCode":Double(reason),"extractMs":extractMs,"associationMs":associationMs,"validationMs":max(0,totalMs-extractMs-associationMs),"layoutMs":totalMs]
        return result
    }
}
