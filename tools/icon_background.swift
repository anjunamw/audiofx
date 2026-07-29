import AppKit
import Foundation

/// Prints the corner-pixel color of an image as an RRGGBB hex string for
/// `sips --padColor`, so the non-square artwork pads to a square icon canvas
/// with its own background color — the same rule the running app uses for its
/// Dock tile. Usage: swift tools/icon_background.swift <image.png>
let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write(Data("Usage: swift icon_background.swift <image.png>\n".utf8))
    exit(2)
}
guard let image = NSImage(contentsOfFile: arguments[1]),
      let tiff = image.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: tiff),
      let corner = bitmap.colorAt(x: 0, y: 0),
      let rgb = corner.usingColorSpace(.deviceRGB) else {
    FileHandle.standardError.write(Data("Cannot sample the corner pixel of \(arguments[1])\n".utf8))
    exit(1)
}
let hex = String(
    format: "%02X%02X%02X",
    Int((rgb.redComponent * 255).rounded()),
    Int((rgb.greenComponent * 255).rounded()),
    Int((rgb.blueComponent * 255).rounded())
)
print(hex)
