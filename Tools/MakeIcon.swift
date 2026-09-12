import AppKit

// Draw the approved blue checkmark mark locally; no font/image download.
guard CommandLine.arguments.count == 2 else {
    fputs("Usage: MakeIcon.swift OUTPUT.iconset\n",stderr); exit(1)
}
let directory = URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
let outputs:[(String,Int)] = [
    ("icon_16x16.png",16),("icon_16x16@2x.png",32),("icon_32x32.png",32),("icon_32x32@2x.png",64),
    ("icon_128x128.png",128),("icon_128x128@2x.png",256),("icon_256x256.png",256),
    ("icon_256x256@2x.png",512),("icon_512x512.png",512),("icon_512x512@2x.png",1024)
]
for (filename,pixels) in outputs {
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:pixels,pixelsHigh:pixels,bitsPerSample:8,
                                        samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,
                                        bytesPerRow:0,bitsPerPixel:0),
          let context = NSGraphicsContext(bitmapImageRep:bitmap) else { fatalError("Cannot create icon bitmap") }
    NSGraphicsContext.saveGraphicsState(); NSGraphicsContext.current = context
    let scale = CGFloat(pixels)/1024
    context.cgContext.scaleBy(x:scale,y:scale)
    let tile = NSBezierPath(roundedRect:NSRect(x:80,y:80,width:864,height:864),xRadius:195,yRadius:195)
    let gradient = NSGradient(starting:NSColor(calibratedRed:0.18,green:0.59,blue:1,alpha:1),
                              ending:NSColor(calibratedRed:0.01,green:0.36,blue:0.94,alpha:1))!
    gradient.draw(in:tile,angle:-90)
    NSColor.white.withAlphaComponent(0.25).setStroke(); tile.lineWidth = 5; tile.stroke()
    let frame = NSBezierPath(roundedRect:NSRect(x:262,y:256,width:500,height:510),xRadius:128,yRadius:128)
    NSColor.white.setStroke(); frame.lineWidth = 42; frame.stroke()
    let check = NSBezierPath(); check.move(to:NSPoint(x:386,y:513)); check.line(to:NSPoint(x:479,y:422)); check.line(to:NSPoint(x:653,y:607))
    check.lineWidth = 56; check.lineCapStyle = .round; check.lineJoinStyle = .round; check.stroke()
    NSGraphicsContext.restoreGraphicsState()
    guard let data = bitmap.representation(using:.png,properties:[:]) else { fatalError("Cannot encode icon") }
    try data.write(to:directory.appendingPathComponent(filename))
}
