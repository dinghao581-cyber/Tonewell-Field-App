import Vision; import CoreImage; import AppKit
let url = URL(fileURLWithPath: CommandLine.arguments[1])
let ctx = CIContext()
func cg(_ i: CIImage) -> CGImage { ctx.createCGImage(i, from: i.extent.integral)! }
let src = CIImage(contentsOf: url)!
func count(_ img: CGImage, rev: Int) -> [CGRect] {
  let r = VNDetectFaceRectanglesRequest(); r.revision = rev
  try! VNImageRequestHandler(cgImage: img).perform([r]); return (r.results ?? []).map(\.boundingBox) }
func tiled(_ base: CIImage, tile: CGFloat, up: CGFloat, rev: Int) -> Int {
  let W = base.extent.width, H = base.extent.height; var boxes: [CGRect] = []
  var y: CGFloat = 0
  while y < H { var x: CGFloat = 0
    while x < W { let r = CGRect(x: x, y: y, width: min(tile, W-x), height: min(tile, H-y))
      let t = base.cropped(to: r).transformed(by: .init(translationX: -x, y: -y)).transformed(by: .init(scaleX: up, y: up))
      for b in count(cg(t), rev: rev) { boxes.append(CGRect(x: x + b.minX*r.width, y: y + b.minY*r.height, width: b.width*r.width, height: b.height*r.height)) }
      x += tile*0.8 }
    y += tile*0.8 }
  var keep: [CGRect] = []
  for b in boxes where !keep.contains(where: { $0.intersection(b).width*$0.intersection(b).height > 0.3*min(b.width*b.height, $0.width*$0.height) }) { keep.append(b) }
  return keep.count }
let revs = VNDetectFaceRectanglesRequest.supportedRevisions.sorted()
for w in [3840.0, 1800.0] {
  let s = src.transformed(by: .init(scaleX: w/src.extent.width, y: w/src.extent.width))
  for rev in revs {
    print("width \(Int(w)) rev\(rev): whole=\(count(cg(s), rev: rev).count) tile1600x1=\(tiled(s, tile: 1600, up: 1, rev: rev)) tile800x2=\(tiled(s, tile: 800, up: 2, rev: rev)) tile500x3=\(tiled(s, tile: 500, up: 3, rev: rev))")
  } }
