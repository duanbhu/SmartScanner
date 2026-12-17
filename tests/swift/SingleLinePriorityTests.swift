import XCTest
@testable import SmartScannerRules
final class SingleLinePriorityTests: XCTestCase {
 func testCustomerNumberLabelAllowsWrappedMainOnly() throws {
  let a=CGRect(x:20,y:20,width:580,height:50),b=CGRect(x:20,y:74,width:160,height:50)
  let lines=[ScanLine("顾客号码:1380013",confidence:0.99,box:a),ScanLine("8000",confidence:0.99,box:b)]
  let o=NumberParser.extract(lines,lineBreaks:true)
  XCTAssertEqual(o.candidates.map(\.value),["13800138000"])
  XCTAssertFalse(o.candidates.first?.direct ?? true)
  var s=ScanSettings();s.minimumConfirmations=2
  let c=try ScanCore(settings:s)
  XCTAssertNil(c.consume(o,ticket:c.ticket(capturedMs:0),nowMs:30))
  XCTAssertEqual(c.consume(o,ticket:c.ticket(capturedMs:200),nowMs:230)?.candidates.first?.value,"13800138000")
  XCTAssertTrue(NumberParser.extract(lines,phoneLineBreaks:false).candidates.isEmpty)
  let masked=[lines[0],ScanLine("159****8000",confidence:0.99,box:b)]
  XCTAssertFalse(NumberParser.extract(masked,lineBreaks:true).candidates.contains{$0.kind == .phone || $0.kind == .virtual})
  let address=[lines[0],ScanLine("顾客地址:1号楼8000",confidence:0.99,box:b)]
  XCTAssertTrue(NumberParser.extract(address,lineBreaks:true).candidates.isEmpty)
 }
 func testEdgePositionWithoutPixelEvidencePreservesTextValidation() throws {
  let image=CGRect(x:0,y:0,width:300,height:80)
  let edge=CGRect(x:0,y:0,width:300,height:40)
  func parse(_ text:String)->ScanObservation {
   NumberParser.extract([ScanLine(text,confidence:0.99,box:edge)],lineBreaks:true,imageBounds:image)
  }
  for text in ["13800138000","13800138000转123"] {
   let c=try ScanCore(settings:ScanSettings()),o=parse(text),t=c.ticket(capturedMs:0)
   c.observeRisks(o,ticket:t,nowMs:20)
   let e=c.consume(o,ticket:t,nowMs:30)
   XCTAssertEqual(e?.candidates.first?.value,text)
   XCTAssertEqual(e?.method,"confidence")
  }
  for text in ["1380013800","13800138000转12","138****8000"] {
   let c=try ScanCore(settings:ScanSettings()),o=parse(text)
   for n in 0..<4 {
    let time=Double(n*200),t=c.ticket(capturedMs:time)
    c.observeRisks(o,ticket:t,nowMs:time+20)
    XCTAssertNil(c.consume(o,ticket:t,nowMs:time+30))
   }
  }
 }
 func testIndependentSwitchesAndSingleLineFastPath() throws {
  let b=CGRect(x:20,y:20,width:240,height:30),next=CGRect(x:20,y:55,width:90,height:30)
  let partial=[ScanLine("13800138",confidence:0.99,box:b),ScanLine("000",confidence:0.99,box:next)]
  XCTAssertTrue(NumberParser.extract(partial,lineBreaks:true,phoneLineBreaks:false,extensionLineBreaks:true).candidates.isEmpty)
  XCTAssertEqual(NumberParser.extract(partial,lineBreaks:false,phoneLineBreaks:true,extensionLineBreaks:false).candidates.first?.value,"13800138000")
  let ext=[ScanLine("13800138000转",confidence:0.99,box:b),ScanLine("1234",confidence:0.99,box:next)]
  XCTAssertEqual(NumberParser.extract(ext,phoneLineBreaks:false,extensionLineBreaks:true).candidates.first?.value,"13800138000转1234")
  XCTAssertTrue(NumberParser.extract(ext,lineBreaks:true,phoneLineBreaks:true,extensionLineBreaks:false).candidates.isEmpty)
  let plain=NumberParser.extract([ScanLine("13800138000",confidence:0.99,box:b),ScanLine("159",confidence:0.99,box:next)],lineBreaks:true)
  let c=try ScanCore(settings:ScanSettings())
  XCTAssertNil(c.consume(plain,ticket:c.ticket(capturedMs:0),nowMs:30))
  XCTAssertNil(c.consume(plain,ticket:c.ticket(capturedMs:200),nowMs:230))
  XCTAssertEqual(c.consume(plain,ticket:c.ticket(capturedMs:400),nowMs:430)?.method,"votes")
 }
 func testPrivacyOutputAndWeakDigitEvidence() throws {
  let b=CGRect(x:20,y:20,width:240,height:30)
  var s=ScanSettings();s.kinds=[.privacy];let c=try ScanCore(settings:s)
  for (n, text) in ["1^_^1234", "*******1234", "934*米*1234"].enumerated() {
   let o=NumberParser.extract([ScanLine(text,confidence:0.99,box:b)])
   let t=Double(n*200)
   let event=c.consume(o,ticket:c.ticket(capturedMs:t),nowMs:t+30)
   if n<2 { XCTAssertNil(event); continue }
   let delivered=try XCTUnwrap(c.deliver(try XCTUnwrap(event).id))
   XCTAssertEqual(delivered.hits,3)
   XCTAssertEqual(delivered.candidates.first?.value,"1******1234")
  }
  let weak=NumberParser.extract([ScanLine("13800138000",confidence:0.99,box:b,characterConfidences:[0.6]+Array(repeating:0.99,count:10))])
  XCTAssertFalse(weak.candidates[0].direct)
  XCTAssertGreaterThan(weak.candidates[0].confidence,0.9)
  for tail in ["转12","***1234","斗米关大1234"] {
   XCTAssertFalse(NumberParser.extract([ScanLine("13800138000"+tail,confidence:0.99,box:b)]).candidates.contains{$0.kind == .phone})
  }
  XCTAssertEqual(NumberParser.extract([ScanLine("13800138000转1234请联系商家",confidence:0.99,box:b)]).candidates.first?.value,"13800138000转1234")
 }
 func testCompleteContextAndPrivacyIsolation() throws {
  let b=CGRect(x:20,y:20,width:260,height:40), image=CGRect(x:0,y:0,width:280,height:130)
  for suffix in ["未知文字","请联系商家","合计12.30"] {
   let o=NumberParser.extract([ScanLine("13800138000"+suffix,confidence:0.99,box:b)],imageBounds:image,clippedBoxes:[b])
   assert(o.candidates.map(\.value)==["13800138000"],"普通尾随文字不应吞掉完整号码")
   let c=try ScanCore(settings:ScanSettings())
   for n in 0..<3 {let t=Double(n*200);let e=c.consume(o,ticket:c.ticket(capturedMs:t),nowMs:t+30);if n<2{assert(e==nil)}else{assert(e != nil)}}
  }
  let privacy=NumberParser.extract([ScanLine("138****",confidence:0.99,box:b),ScanLine("8000",confidence:0.99,box:CGRect(x:20,y:65,width:90,height:40))],lineBreaks:true,imageBounds:image)
  assert(!privacy.candidates.contains{$0.kind == .privacy},"隐私号禁止跨行")
  let c=try ScanCore(settings:ScanSettings())
  for n in 0..<3 {let o=NumberParser.extract([ScanLine("13800138000",confidence:0.99,box:b)],imageBounds:image,clippedBoxes:[b]);let t=Double(n*200);let e=c.consume(o,ticket:c.ticket(capturedMs:t),nowMs:t+30);if n<2{assert(e==nil)}else{assert(e != nil)}}
  print("Single-line priority checks passed")
 }
}
