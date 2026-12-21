// SPDX-FileCopyrightText: 2026 ReelMend contributors
// SPDX-License-Identifier: GPL-3.0-only
import AppKit
let n = 1024
let image=NSImage(size:NSSize(width:n,height:n))
image.lockFocus()
let square = NSBezierPath(roundedRect:NSRect(x:76,y:76,width:872,height:872),xRadius:196,yRadius:196)
let shadow=NSShadow()
shadow.shadowColor=NSColor.black.withAlphaComponent(0.45);shadow.shadowOffset=CGSize(width:0,height:-14);shadow.shadowBlurRadius=22
NSGraphicsContext.saveGraphicsState()
shadow.set()
NSColor.black.setFill();square.fill()
NSGraphicsContext.restoreGraphicsState()
let blue=NSColor(srgbRed:0.11,green:0.24,blue:0.32,alpha:1)
let black=NSColor(srgbRed:0.027,green:0.055,blue:0.11,alpha:1)
NSGradient(starting:blue,ending:black)!.draw(in:square,angle:-72)
NSColor.white.withAlphaComponent(0.13).setStroke(); square.lineWidth=4;square.stroke()
let mint=NSColor(srgbRed:0.38,green:1,blue:0.86,alpha:1)
let cyan=NSColor(srgbRed:0.16,green:0.67,blue:0.89,alpha:1)
let film=NSBezierPath(roundedRect:NSRect(x:188,y:266,width:648,height:492),xRadius:63,yRadius:63)
film.windingRule = .evenOdd
film.appendRoundedRect(NSRect(x:230,y:350,width:564,height:324),xRadius:27,yRadius:27)
for i in 0..<8 {
    for y in [292,698] {
        film.appendRoundedRect(NSRect(x:232+i*74,y:y,width:42,height:34),xRadius:8,yRadius:8)
    }
}
NSGradient(starting:mint,ending:cyan)!.draw(in:film,angle:-68)
let shape=NSBezierPath()
shape.move(to:.init(x:448,y:408)); shape.line(to:.init(x:613,y:512));shape.line(to:.init(x:448,y:616));shape.close()
shape.lineJoinStyle = .round;shape.lineWidth=26
mint.setFill();mint.setStroke();shape.fill();shape.stroke()
image.unlockFocus()
let bitmap=NSBitmapImageRep(data:image.tiffRepresentation!)!
try bitmap.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:CommandLine.arguments[1]))
