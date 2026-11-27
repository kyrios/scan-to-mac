import CoreGraphics
import CoreText
import Foundation
import ImageIO
import Vision

enum OutputFormat: String, CaseIterable, Codable, Identifiable {
    case pdf, jpeg

    var id: String { rawValue }
    var title: String { self == .pdf ? "PDF" : "JPEG" }
}

/// Turns the scanned JPEG pages into files.
enum OutputWriter {
    /// Writes the pages and returns the files created.
    static func write(pages input: [Data], format: OutputFormat, ocr: Bool, grayscale: Bool = false,
                      dpi: Int, folder: URL, date: Date = Date()) throws -> [URL] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = baseName(for: date)
        let pages = grayscale ? input.map { grayJPEG($0) ?? $0 } : input
        switch format {
        case .pdf:
            let url = uniqueURL(folder: folder, stem: stem, ext: "pdf")
            try writePDF(pages: pages, ocr: ocr, fallbackDPI: dpi, to: url)
            return [url]
        case .jpeg:
            return try pages.enumerated().map { index, data in
                let suffix = pages.count > 1 ? " p\(index + 1)" : ""
                let url = uniqueURL(folder: folder, stem: stem + suffix, ext: "jpg")
                try data.write(to: url, options: .atomic)
                return url
            }
        }
    }

    static func baseName(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "Scan \(f.string(from: date))"
    }

    static func uniqueURL(folder: URL, stem: String, ext: String) -> URL {
        var url = folder.appendingPathComponent("\(stem).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(stem) (\(n)).\(ext)")
            n += 1
        }
        return url
    }

    static func writePDF(pages: [Data], ocr: Bool, fallbackDPI: Int, to url: URL) throws {
        let temp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).pdf")
        guard let context = CGContext(temp as CFURL, mediaBox: nil, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        for data in pages {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { continue }
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let dpiX = (props?[kCGImagePropertyDPIWidth] as? Double) ?? Double(fallbackDPI)
            let dpiY = (props?[kCGImagePropertyDPIHeight] as? Double) ?? dpiX
            var box = CGRect(x: 0, y: 0,
                             width: Double(image.width) / dpiX * 72,
                             height: Double(image.height) / dpiY * 72)
            let info = [kCGPDFContextMediaBox: Data(bytes: &box, count: MemoryLayout<CGRect>.size)] as CFDictionary
            context.beginPDFPage(info)
            context.draw(image, in: box)
            if ocr { drawInvisibleText(recognize(image), in: box, context: context) }
            context.endPDFPage()
        }
        context.closePDF()
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        try FileManager.default.moveItem(at: temp, to: url)
    }

    /// Converts a color JPEG page to an 8-bit gray JPEG, keeping its resolution.
    /// (The printer's own gray modes squeeze the tones into 128–255.)
    static func grayJPEG(_ data: Data, quality: Double = 0.8) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let gray = context.makeImage() else { return nil }

        var props = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        props[kCGImageDestinationLossyCompressionQuality] = quality
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, gray, [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImagePropertyDPIWidth: props[kCGImagePropertyDPIWidth] ?? 300,
            kCGImagePropertyDPIHeight: props[kCGImagePropertyDPIHeight] ?? 300,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    // MARK: OCR

    static func recognize(_ image: CGImage) -> [(String, CGRect)] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = ["de-DE", "en-US"]
        do {
            try VNImageRequestHandler(cgImage: image).perform([request])
        } catch {
            return []
        }
        return (request.results ?? []).compactMap { observation in
            observation.topCandidates(1).first.map { ($0.string, observation.boundingBox) }
        }
    }

    /// Lays the recognized text over the image as invisible text, which makes the
    /// PDF searchable and selectable (Spotlight, Preview, Finder).
    static func drawInvisibleText(_ lines: [(String, CGRect)], in box: CGRect, context: CGContext) {
        let baseSize: CGFloat = 12
        let font = CTFontCreateWithName("Helvetica" as CFString, baseSize, nil)
        context.saveGState()
        context.setTextDrawingMode(.invisible)
        for (text, normalized) in lines {
            // Vision boxes are normalized with the origin bottom-left, like PDF space.
            let rect = CGRect(x: normalized.minX * box.width, y: normalized.minY * box.height,
                              width: normalized.width * box.width, height: normalized.height * box.height)
            let attributed = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            guard width > 0, rect.height > 0 else { continue }
            let scale = rect.height / baseSize
            context.textMatrix = CGAffineTransform(scaleX: rect.width / width, y: scale)
            context.textPosition = CGPoint(x: rect.minX, y: rect.minY + rect.height * 0.2)
            CTLineDraw(line, context)
        }
        context.restoreGState()
    }
}
