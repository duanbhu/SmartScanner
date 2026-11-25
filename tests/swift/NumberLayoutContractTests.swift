import XCTest
@testable import SmartScannerRules
final class NumberLayoutContractTests: XCTestCase {
 func testCompetitionBoundariesAndBudget() throws {
  let a=CGRect(x:20,y:20,width:280,height:30),b=CGRect(x:20,y:60,width:150,height:30)
  func line(_ s:String,_ box:CGRect)->ScanLine{ScanLine(s,confidence:0.99,box:box)}
  func parse(_ ls:[ScanLine])->ScanObservation{NumberParser.extract(ls,lineBreaks:true,imageBounds:CGRect(x:0,y:0,width:640,height:640))}
  let fourth=parse([line("13800138000转123",a),line("4",b)])
  XCTAssertEqual(fourth.candidates.map(\.value),["13800138000转1234"])
  let faint=NumberParser.extract([line("13800138000转123",a),ScanLine("4",confidence:0.3,box:b)],lineBreaks:true)
  XCTAssertEqual(faint.candidates.map(\.value),["13800138000转123"])
  let twoVirtual=parse([line("13800138000转1234 15900139000转5678",a)])
  XCTAssertEqual(Set(twoVirtual.candidates.map(\.value)),Set(["13800138000转1234","15900139000转5678"]))
  let weakFourth=parse([line("13800138000转123",a),line("4",CGRect(x:200,y:60,width:30,height:30))])
  XCTAssertEqual(weakFourth.candidates.map(\.value),["13800138000转123"])
  let wholeRow=parse([line("随机字段:13800138000",a),line("1234",b)])
  XCTAssertEqual(wholeRow.candidates.map(\.value),["13800138000"])
  let unknownLatin=parse([line("Text:1380013",a),line("8000",b)])
  XCTAssertEqual(unknownLatin.candidates.map(\.value),["13800138000"])
  let courier=parse([line("YT13800138000 15900139000",a)])
  XCTAssertEqual(courier.candidates.map(\.value),["15900139000"])
  let maskAndPhone=parse([line("138****8000 13800138000",a)])
  let maskCore=try ScanCore(settings:ScanSettings())
  var maskEvent:ScanEvent?
  for n in 0..<3 { let time=Double(n*200);maskEvent=maskCore.consume(maskAndPhone,ticket:maskCore.ticket(capturedMs:time),nowMs:time+30) }
  XCTAssertEqual(maskEvent?.candidates.map(\.value),["13800138000"])
  let digitPieces=Array("13800138000").map(String.init)+["转"]+Array("1234").map(String.init)
  let digitRows=digitPieces.enumerated().map { line($0.element,CGRect(x:20,y:20+Double($0.offset)*25,width:15,height:20)) }
  XCTAssertEqual(parse(digitRows).candidates.map(\.value),["13800138000转1234"])
  let independent=parse([line("13800",a),line("15900139000",b)])
  XCTAssertEqual(independent.candidates.map(\.value),["15900139000"])
  let core=try ScanCore(settings:ScanSettings())
  XCTAssertNotNil(core.consume(independent,ticket:core.ticket(capturedMs:0),nowMs:30))
  let sameRow=parse([line("13800138000 15900139000",a)])
  XCTAssertEqual(sameRow.candidates.count,2)
  let actual=try ScanCore(settings:ScanSettings())
  XCTAssertNil(actual.consume(sameRow,ticket:actual.ticket(capturedMs:0),nowMs:30))
  let repeatCore=try ScanCore(settings:ScanSettings()),observation=parse([line("1380013",a),line("8000",b)])
  let ticket=repeatCore.ticket(capturedMs:0)
  for _ in 0..<6{XCTAssertNil(repeatCore.consume(observation,ticket:ticket,nowMs:30))}
  let many=(0..<70).map{line("备注",CGRect(x:0,y:Double($0)*40,width:200,height:30))}
  let crowded=(0..<40).map { line("1380013"+String(format:"%04d",8000+$0),CGRect(x:20,y:Double($0)*100,width:280,height:30)) }
  let crowdCore=try ScanCore(settings:ScanSettings())
  _=crowdCore.consume(parse(crowded),ticket:crowdCore.ticket(capturedMs:0),nowMs:30)
  XCTAssertLessThanOrEqual(crowdCore.trackedFieldCount,32)
  let capped=parse(many)
  XCTAssertEqual(capped.layoutMetrics["budgetExceeded"],1)
  XCTAssertLessThanOrEqual(capped.layoutMetrics["fragmentCount"] ?? 999,64)
  let protected=parse(many+[line("13800138000",CGRect(x:0,y:3000,width:200,height:30))])
  XCTAssertEqual(protected.candidates.map(\.value),["13800138000"])
 }
 func testSharedLayoutContract() throws {
  let root=URL(fileURLWithPath:#filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
  let data=try Data(contentsOf:root.appendingPathComponent("docs/number-layout-vnext-cases.json"))
  let json=try JSONSerialization.jsonObject(with:data) as! [String:Any]
  for row in json["cases"] as! [[String:Any]] {
   let name=row["id"] as! String,options=row["options"] as! [String:Any],expected=row["expected"] as! [String:Any]
   let lines=(row["lines"] as! [[String:Any]]).map { l -> ScanLine in let b=l["box"] as! [Double];return ScanLine(l["text"] as! String,confidence:l["confidence"] as! Double,box:CGRect(x:b[0],y:b[1],width:b[2],height:b[3])) }
   var s=ScanSettings();s.kinds=Set((options["kinds"] as! [String]).compactMap(ScanKind.init(rawValue:)));s.minimumConfirmations=2
   let o=NumberParser.extract(lines,imageBounds:CGRect(x:0,y:0,width:640,height:640),phoneLineBreaks:options["phoneLineBreaks"] as? Bool,extensionLineBreaks:options["extensionLineBreaks"] as? Bool)
   let c=try ScanCore(settings:s)
   let wanted=(expected["selected"] as! [[String:Any]]).map{$0["kind"] as! String+":"+($0["value"] as! String)}.sorted()
   var delivered:[String]=[]
   for n in 0..<4 {
    let time=Double(n*200),ticket=c.ticket(capturedMs:time)
    if let e=c.consume(o,ticket:ticket,nowMs:time+30),let e=c.deliver(e.id){delivered += e.candidates.map(\.key);XCTAssertGreaterThanOrEqual(n+1,expected["minimumDistinctFrames"] as? Int ?? 1,name)}
   }
   XCTAssertEqual(delivered.sorted(),wanted,name)
   if wanted.isEmpty {
    let reasons=["noFragment":1,"privacyExcluded":2,"outsideNeighborhood":3,"fieldBoundary":4,"invalidMain":5,"incompleteExtension":6,"associationAmbiguous":7,"targetConflict":8,"outputKindDisabled":9,"waitingForConfirmations":10,"budgetExceeded":11]
    let actual=c.performanceMetrics["decisionReasonCode"] as? Int ?? 0
    XCTAssertEqual(actual,reasons[expected["reason"] as! String],name)
   }
  }
 }
}
