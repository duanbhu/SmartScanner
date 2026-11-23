import Foundation
import CoreGraphics

/// Candidate-local scores; mixed-context lines, corrected digits and merged lines cannot direct-confirm.
public enum NumberParser {
    private static let phone = #"1[3-9][0-9](?:[ -]?[0-9]{4}){2}"#
    private static let extensionWord = #"(?:车?[转专]|ext\.?|分机|[$#*,，;；.。:：/／|｜·•~〜_-])"#
    private static let extensionSeparator = #"(?:\s*"# + extensionWord + #"\s*|[ \t]+|(?=[0-9]))"#
    private static func matches(_ pattern: String, _ text: String) -> [NSTextCheckingResult] {
        (try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]).matches(in: text, range: NSRange(text.startIndex..., in: text))) ?? []
    }
    private static func part(_ match: NSTextCheckingResult, _ group: Int, _ text: String) -> String {
        guard let range = Range(match.range(at: group), in: text) else { return "" }; return String(text[range])
    }
    private static func digits(_ text: String) -> String { text.filter { $0 >= "0" && $0 <= "9" } }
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
                let value = String(raw.prefix(raw.dropFirst().first?.isNumber == true ? 3 : 1)) + (raw.dropFirst().first?.isNumber == true ? "****" : "******") + String(raw.suffix(4))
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
    static func extract(_ lines:[ScanLine], lineBreaks:Bool = false, imageBounds:CGRect = .zero, clippedBoxes:[CGRect] = [], verticalClippedBoxes:[CGRect] = []) -> ScanObservation {
        var effectiveClips=clippedBoxes
        struct Row { var text:String; var box:CGRect; var confidence:Double; var split:Bool }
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
        let labelPattern = #"^\s*(?:手机(?:号码)?|虚拟(?:号码|号)?|备用(?:号码|号)?|电话|联系(?:电话)?|话|机号码|机号)[：:\s]*"#
        func labeled(_ s:String)->Bool { !re(labelPattern,s).isEmpty }
        func payload(_ s:String)->String {
            var v=normalize(s)
            if let m=re(labelPattern,v).first,let r=Range(m.range,in:v) { v.removeSubrange(r) }
            return v.trimmingCharacters(in:.whitespacesAndNewlines)
        }
        func mask(_ s:String)->(String,String,String,Bool)? {
            guard let m=re(#"^([0-9]{0,3})([^0-9\s]+)([0-9]{0,4})$"#,s).first else { return nil }
            let prefix=text(m,1,s),body=text(m,2,s),tail=text(m,3,s)
            let strong=body.contains { "*＊xX×•·^".contains($0) }
            let weak=Set("*＊xX×•·^_斗米关大美长女本水#+$okatOKAT")
            // Asterisks in a masked name do not make the whole line a phone mask.
            guard body.allSatisfy({ weak.contains($0) || (!$0.isLetter && !$0.isNumber && !$0.isWhitespace) }) else { return nil }
            return (prefix,body,tail,strong)
        }
        func extensionTail(_ s:String)->Bool {
            !re(#"^\s*(?:(?:车?[转专]|分机|ext\.?)[：:\s]*[0-9]{0,4}|[^0-9\s]{0,1}\s*[0-9]{1,4}|[^\p{L}0-9\s]{1,4})\s*$"#,s).isEmpty
        }
        func startsNumber(_ s:String)->Bool { !re(#"^1[3-9][0-9]"#,s).isEmpty }
        func address(_ s:String)->Bool { !re(#"^\s*(?:地址|姓名|实付|原价|商品|备注)[：:\s]"#,s).isEmpty }
        func adjacent(_ a:Row,_ b:Row)->Bool {
            guard !a.box.isEmpty,!b.box.isEmpty else { return false }
            let h=max(a.box.height,b.box.height),ratio=a.box.height/max(1,b.box.height)
            return b.box.midY-a.box.midY>=min(a.box.height,b.box.height)*0.35 && b.box.minY-a.box.maxY<=h*1.5 && ratio>=0.7 && ratio<=1.4 &&
                (a.box.intersects(CGRect(x:b.box.minX,y:a.box.minY,width:b.box.width,height:a.box.height)) || abs(a.box.minX-b.box.minX)<=max(a.box.width,b.box.width))
        }
        var rows:[Row]=[]
        for line in lines.sorted(by: { $0.box.minY == $1.box.minY ? $0.box.minX<$1.box.minX : $0.box.minY<$1.box.minY }) {
            let index=rows.indices.filter { index in
                let row=rows[index],a=row.box,b=line.box
                guard !a.isEmpty,!b.isEmpty else { return false }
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
            } else { rows.append(Row(text:line.text,box:line.box,confidence:line.confidence,split:false)) }
        }
        rows.sort { $0.box.minY == $1.box.minY ? $0.box.minX<$1.box.minX : $0.box.minY<$1.box.minY }
        var fields:[ScanField]=[]; var all:[ScanCandidate]=[]; var hints=Set<String>()
        var i=0
        while i<rows.count {
            let first=rows[i]; var group=[first]; let firstPayload=payload(first.text)
            if address(first.text) { i+=1;continue }
            let firstMask=mask(firstPayload)
            let startDigits=digits(firstPayload)
            let legacy=lexicalExtract([ScanLine(firstPayload,confidence:first.confidence,box:first.box)]).candidates
            guard firstMask != nil || startsNumber(firstPayload) || !legacy.isEmpty else { i+=1;continue }
            var j=i+1
            if lineBreaks {
                while j<rows.count && group.count<3 {
                    let next=rows[j];let p=payload(next.text)
                    guard adjacent(group.last!,next),!labeled(next.text),!address(next.text),mask(p)==nil else { break }
                    let consumed=digits(group.map { payload($0.text) }.joined()).count
                    let simple = p.filter { !$0.isNumber && !$0.isWhitespace }.count<=6
                    guard simple else { break }
                    if firstMask != nil { guard group.count==1, !re(#"^[0-9]{4}$"#,p).isEmpty else { break } }
                    else if consumed>=11 {
                        let lastExtensionDigit = consumed==14 && !re(#"^[0-9]$"#,p).isEmpty
                        guard group.count==1,(consumed<14 || lastExtensionDigit),!p.isEmpty,extensionTail(p) else { break }
                    }
                    group.append(next);j+=1
                    if firstMask != nil || digits(group.map{payload($0.text)}.joined()).count>=14 { break }
                }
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
                candidates.append(ScanCandidate(kind:kind,value:value,confidence:score,direct:direct,box:box))
            }
            if let masked=mask(compact) {
                privacyOnly=true
                let (prefix,body,tail,strong)=masked
                base=prefix
                if strong && tail.count==4 {
                    let standard3 = prefix.count==3 && !re(#"^1[3-9][0-9]$"#,prefix).isEmpty && body.count>=3 && body.count<=7
                    let standard1 = prefix=="1" && body.count==6 && body.allSatisfy { "*＊xX×•·".contains($0) }
                    emit(.privacy,prefix+(standard3 ? "****" : (standard1 ? "******" : "*"))+tail)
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
                            let after=rest.dropFirst(gap.count)
                            let explicit = !re(#"转|专|ext|分机"#,gap).isEmpty || !re(#"转|专|ext|分机"#,payload(first.text)).isEmpty
                            let crossBare = group.count>1 && startDigits.count==11 && !explicit && gap.trimmingCharacters(in:.whitespaces).isEmpty && !first.text.contains("虚拟") && !first.text.contains("备用")
                            let validGap = gap.count<=4 && !gap.contains("地址") && !gap.contains("手机") && !(gap.filter { "*＊xX×•·".contains($0) }.count>1)
                            if rest.isEmpty { emit(.phone,base,group.count==1 && !first.split && normalize(first.text)==first.text && (first.text.trimmingCharacters(in:.whitespacesAndNewlines)==firstPayload || labeled(first.text))) }
                            else if ext.isEmpty || ext.count<3 { risks.insert(.incompleteExtension); hints.insert(base) }
                            else if (3...4).contains(ext.count) && after.allSatisfy({ $0.isNumber || $0.isWhitespace }) && validGap {
                                let ambiguousDigitMarker = gap.trimmingCharacters(in:.whitespaces).isEmpty && ((ext.hasPrefix("4") || ext.hasPrefix("5")) && ext.count==4)
                                if crossBare || ambiguousDigitMarker { risks.insert(.ambiguous) }
                                else { emit(.virtual,base+"转"+ext,legacy.contains { $0.kind == .virtual && $0.value == base+"转"+ext && $0.direct } && group.count==1 && !first.split && normalize(first.text)==first.text && (first.text.trimmingCharacters(in:.whitespacesAndNewlines)==firstPayload || labeled(first.text)));hints.insert(base) }
                            } else { risks.insert(.ambiguous) }
                        }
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
            if (isClipped && !readableVirtual) || (!verticalCuts.isEmpty && !completePhone && !readableVirtual) { risks.insert(.clipped);effectiveClips+=verticalCuts }
            if !candidates.isEmpty || !base.isEmpty || !risks.isEmpty {
                let field=ScanField(anchor:first.box,box:box,candidates:candidates,risks:risks,baseHint:base,interior:interior,privacyOnly:privacyOnly)
                fields.append(field);all+=candidates
            }
        }
        return ScanObservation(candidates:all,extensionBases:hints,fields:fields,sourceLines:lines,imageBounds:imageBounds,clippedBoxes:effectiveClips)
    }
}
