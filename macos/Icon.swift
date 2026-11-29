// Original Lecturer artwork: an open notebook with a voice waveform.
// Draw at full resolution; iconutil builds all macOS icon representations.
import AppKit

let output = CommandLine.arguments[1]
let size = NSSize(width: 1024, height: 1024)
let image = NSImage(size: size)
image.lockFocus()
let tile = NSBezierPath(roundedRect: NSRect(x: 28, y: 28, width: 968, height: 968), xRadius: 215, yRadius: 215)
NSGradient(starting: NSColor(calibratedRed: 0.12, green: 0.23, blue: 0.51, alpha: 1),
           ending: NSColor(calibratedRed: 0.12, green: 0.66, blue: 0.64, alpha: 1))!.draw(in: tile, angle: 45)
let book = NSBezierPath()
book.move(to: NSPoint(x: 180, y: 290))
book.line(to: NSPoint(x: 180, y: 720))
book.curve(to: NSPoint(x: 512, y: 680), controlPoint1: NSPoint(x: 300, y: 760), controlPoint2: NSPoint(x: 405, y: 740))
book.curve(to: NSPoint(x: 844, y: 720), controlPoint1: NSPoint(x: 620, y: 740), controlPoint2: NSPoint(x: 724, y: 760))
book.line(to: NSPoint(x: 844, y: 290))
book.curve(to: NSPoint(x: 512, y: 250), controlPoint1: NSPoint(x: 724, y: 330), controlPoint2: NSPoint(x: 620, y: 310))
book.curve(to: NSPoint(x: 180, y: 290), controlPoint1: NSPoint(x: 405, y: 310), controlPoint2: NSPoint(x: 300, y: 330))
book.close()
NSColor.white.withAlphaComponent(0.96).setFill(); book.fill()
let spine = NSBezierPath()
spine.move(to: NSPoint(x: 512, y: 285)); spine.line(to: NSPoint(x: 512, y: 650))
spine.lineWidth = 8
NSColor(calibratedRed: 0.77, green: 0.88, blue: 0.91, alpha: 1).setStroke(); spine.stroke()
for (index, height) in [60.0, 120, 195, 105, 155, 230, 145, 90, 50].enumerated() {
    let bar = NSBezierPath(roundedRect: NSRect(x: 270 + Double(index) * 53, y: 485 - height / 2, width: 27, height: height), xRadius: 13, yRadius: 13)
    NSColor(calibratedRed: 0.10, green: 0.42, blue: 0.53, alpha: 1).setFill(); bar.fill()
}
image.unlockFocus()
let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
