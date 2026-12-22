import AppKit
import Foundation

enum WatchFaceClockPosition: String, Equatable {
    case top
    case bottom
}

@MainActor
enum WatchFaceBuilder {
    private struct Entry {
        let name: String
        let data: Data
    }

    static func create(from sourceURL: URL, clockPosition: WatchFaceClockPosition) throws -> URL {
        guard let sourceImage = NSImage(contentsOf: sourceURL), sourceImage.size.width > 0, sourceImage.size.height > 0 else {
            throw WatchFaceBuilderError.unreadableImage
        }

        let fileManager = FileManager.default
        let workingDirectory = fileManager.temporaryDirectory
            .appendingPathComponent("rcGPT-watchface-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: workingDirectory) }

        let resourcesDirectory = workingDirectory.appendingPathComponent("Resources", isDirectory: true)
        try fileManager.createDirectory(at: resourcesDirectory, withIntermediateDirectories: true)
        try fileManager.createDirectory(
            at: workingDirectory.appendingPathComponent("complicationData/top", isDirectory: true),
            withIntermediateDirectories: true
        )

        let imageName = "\(UUID().uuidString).jpg"
        let photoData = try render(sourceImage, size: NSSize(width: 384, height: 480), fileType: .jpeg)
        let snapshotData = try render(sourceImage, size: NSSize(width: 623, height: 757), fileType: .png)
        let borderlessSnapshotData = try render(sourceImage, size: NSSize(width: 486, height: 591), fileType: .png)
        try photoData.write(to: resourcesDirectory.appendingPathComponent(imageName), options: .atomic)
        try snapshotData.write(to: workingDirectory.appendingPathComponent("snapshot.png"), options: .atomic)
        try borderlessSnapshotData.write(to: workingDirectory.appendingPathComponent("no_borders_snapshot.png"), options: .atomic)

        let face = [
            "customization": ["color": "none", "content": "custom", "position": clockPosition.rawValue],
            "resource directory": true,
            "face type": "photos",
            "complications": ["top": ["app": "date"]],
            "version": 4
        ] as [String: Any]
        let complicationTemplate: [String: Any] = [
            "metadata": [:],
            "creationDate": 1_618_078_903.389925,
            "textProvider": [
                "date": 496_310_970,
                "class": "CLKDateTextProvider",
                "_uppercase": true,
                "calendarUnits": 528
            ],
            "class": "CLKComplicationTemplateUtilitarianSmallFlat",
            "version": 30_000
        ]
        let metadata: [String: Any] = [
            "device_size": 2,
            "complications_bundle_ids": [
                "top": "com.apple.nanotimekit.internal",
                "bottom": "com.apple.nanotimekit.off"
            ],
            "complications_item_ids": [String: String](),
            "complication_sample_templates": ["top": complicationTemplate],
            "complications_names": ["top": "Date", "bottom": "Off"],
            "version": 2
        ]

        let analysis: [String: Any] = [
            "bgBrightness": 0.3,
            "bgHue": 0.5,
            "bgSaturation": 0.2,
            "coloredText": false,
            "complexBackground": false,
            "shadowBrightness": 0.1,
            "shadowHue": 0.5,
            "shadowSaturation": 0.1,
            "textBrightness": 0.9,
            "textHue": 0.5,
            "textSaturation": 0.1,
            "version": 1
        ]
        let imageInfo: [String: Any] = [
            "bottomAnalysis": analysis,
            "cropH": 480,
            "cropW": 384,
            "cropX": 0,
            "cropY": 0,
            "imageURL": imageName,
            "irisDuration": 0,
            "irisStillDisplayTime": 0,
            "irisVideoURL": "",
            "isIris": false,
            "leftAnalysis": analysis,
            "localIdentifier": "\(UUID().uuidString)/L0/001",
            "modificationDate": Date(),
            "originalCropH": 480,
            "originalCropW": 384,
            "originalCropX": 0,
            "originalCropY": 0,
            "rightAnalysis": analysis,
            "topAnalysis": analysis
        ]
        let images = ["imageList": [imageInfo], "version": 1] as [String: Any]

        let faceData = try JSONSerialization.data(withJSONObject: face, options: [.prettyPrinted, .sortedKeys])
        let metadataData = try JSONSerialization.data(withJSONObject: metadata, options: [.prettyPrinted, .sortedKeys])
        let imagesData = try PropertyListSerialization.data(fromPropertyList: images, format: .xml, options: 0)
        try faceData.write(to: workingDirectory.appendingPathComponent("face.json"), options: .atomic)
        try metadataData.write(to: workingDirectory.appendingPathComponent("metadata.json"), options: .atomic)
        try imagesData.write(to: resourcesDirectory.appendingPathComponent("Images.plist"), options: .atomic)

        let entries = [
            Entry(name: "complicationData/", data: Data()),
            Entry(name: "complicationData/top/", data: Data()),
            Entry(name: "snapshot.png", data: snapshotData),
            Entry(name: "metadata.json", data: metadataData),
            Entry(name: "face.json", data: faceData),
            Entry(name: "Resources/", data: Data()),
            Entry(name: "Resources/\(imageName)", data: photoData),
            Entry(name: "Resources/Images.plist", data: imagesData),
            Entry(name: "no_borders_snapshot.png", data: borderlessSnapshotData)
        ]
        let archiveData = try makeZIP(entries: entries)
        let outputURL = fileManager.temporaryDirectory
            .appendingPathComponent("Photo-Watch-Face-\(UUID().uuidString.prefix(8)).watchface")
        try archiveData.write(to: outputURL, options: .atomic)
        return outputURL
    }

    private static func render(_ image: NSImage, size: NSSize, fileType: NSBitmapImageRep.FileType) throws -> Data {
        let canvas = NSImage(size: size)
        canvas.lockFocus()
        NSColor.black.setFill()
        NSRect(origin: .zero, size: size).fill()

        let scale = max(size.width / image.size.width, size.height / image.size.height)
        let drawSize = NSSize(width: image.size.width * scale, height: image.size.height * scale)
        let drawRect = NSRect(
            x: (size.width - drawSize.width) / 2,
            y: (size.height - drawSize.height) / 2,
            width: drawSize.width,
            height: drawSize.height
        )
        image.draw(
            in: drawRect,
            from: NSRect(origin: .zero, size: image.size),
            operation: .copy,
            fraction: 1,
            respectFlipped: false,
            hints: [.interpolation: NSImageInterpolation.high]
        )
        canvas.unlockFocus()

        guard let tiff = canvas.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.representation(using: fileType, properties: fileType == .jpeg ? [.compressionFactor: 0.92] : [:]) else {
            throw WatchFaceBuilderError.couldNotRender
        }
        return data
    }

    private static func makeZIP(entries: [Entry]) throws -> Data {
        guard entries.count <= Int(UInt16.max) else { throw WatchFaceBuilderError.archiveTooLarge }
        var archive = Data()
        var centralDirectory = Data()
        let now = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: Date())
        let year = min(max(now.year ?? 1980, 1980), 2107)
        let dosTime = UInt16(((now.hour ?? 0) << 11) | ((now.minute ?? 0) << 5) | ((now.second ?? 0) / 2))
        let dosDate = UInt16(((year - 1980) << 9) | ((now.month ?? 1) << 5) | (now.day ?? 1))

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            guard entry.data.count <= Int(UInt32.max), archive.count <= Int(UInt32.max),
                  nameData.count <= Int(UInt16.max) else { throw WatchFaceBuilderError.archiveTooLarge }
            let crc = crc32(entry.data)
            let localOffset = UInt32(archive.count)
            archive.appendLE(UInt32(0x04034b50))
            archive.appendLE(UInt16(20))
            archive.appendLE(UInt16(0))
            archive.appendLE(UInt16(0))
            archive.appendLE(dosTime)
            archive.appendLE(dosDate)
            archive.appendLE(crc)
            archive.appendLE(UInt32(entry.data.count))
            archive.appendLE(UInt32(entry.data.count))
            archive.appendLE(UInt16(nameData.count))
            archive.appendLE(UInt16(0))
            archive.append(nameData)
            archive.append(entry.data)

            centralDirectory.appendLE(UInt32(0x02014b50))
            centralDirectory.appendLE(UInt16(20))
            centralDirectory.appendLE(UInt16(20))
            centralDirectory.appendLE(UInt16(0))
            centralDirectory.appendLE(UInt16(0))
            centralDirectory.appendLE(dosTime)
            centralDirectory.appendLE(dosDate)
            centralDirectory.appendLE(crc)
            centralDirectory.appendLE(UInt32(entry.data.count))
            centralDirectory.appendLE(UInt32(entry.data.count))
            centralDirectory.appendLE(UInt16(nameData.count))
            centralDirectory.appendLE(UInt16(0))
            centralDirectory.appendLE(UInt16(0))
            centralDirectory.appendLE(UInt16(0))
            centralDirectory.appendLE(UInt16(0))
            centralDirectory.appendLE(UInt32(entry.name.hasSuffix("/") ? 0x10 : 0))
            centralDirectory.appendLE(localOffset)
            centralDirectory.append(nameData)
        }

        guard centralDirectory.count <= Int(UInt32.max), archive.count <= Int(UInt32.max) else {
            throw WatchFaceBuilderError.archiveTooLarge
        }
        let centralOffset = UInt32(archive.count)
        archive.append(centralDirectory)
        archive.appendLE(UInt32(0x06054b50))
        archive.appendLE(UInt16(0))
        archive.appendLE(UInt16(0))
        archive.appendLE(UInt16(entries.count))
        archive.appendLE(UInt16(entries.count))
        archive.appendLE(UInt32(centralDirectory.count))
        archive.appendLE(centralOffset)
        archive.appendLE(UInt16(0))
        return archive
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc = UInt32.max
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xedb88320 : crc >> 1
            }
        }
        return crc ^ UInt32.max
    }
}

private enum WatchFaceBuilderError: LocalizedError {
    case unreadableImage
    case couldNotRender
    case archiveTooLarge

    var errorDescription: String? {
        switch self {
        case .unreadableImage: return "Image Playground returned an image that rcGPT could not read."
        case .couldNotRender: return "rcGPT could not prepare the Apple Watch face images."
        case .archiveTooLarge: return "The generated Apple Watch face is too large to package."
        }
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var littleEndianValue = value.littleEndian
        Swift.withUnsafeBytes(of: &littleEndianValue) { append(contentsOf: $0) }
    }
}
