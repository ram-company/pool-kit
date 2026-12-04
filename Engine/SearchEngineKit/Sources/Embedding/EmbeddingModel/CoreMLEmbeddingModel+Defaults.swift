import Accelerate
@preconcurrency import CoreGraphics
@preconcurrency import CoreML
import Foundation

// MARK: - CoreMLEmbeddingModel + default image input construction

extension CoreMLEmbeddingModel {

    func releaseTextResources() { }

    func makeImageBatchInput(images: [PlatformImage],
                             context: ImageBatchInputContext) async throws -> ImageBatchInput {
        guard !images.isEmpty, images.count <= context.batchSize else {
            throw EmbedderError.imagePreprocessingFailed
        }

        let cgImages = try images.map { image in
            guard let cgImage = image.engineCGImage else {
                throw EmbedderError.imagePreprocessingFailed
            }
            return cgImage
        }

        let imageSize = imageSize
        let multiArray = context.multiArray
        try await packImagesIntoMultiArray(
            cgImages: cgImages,
            imageSize: imageSize,
            multiArray: multiArray,
        )

        return ImageBatchInput(
            multiArray: multiArray,
            inputName: context.inputName,
            realCount: images.count,
            fixedBatchSize: context.batchSize,
        )
    }
}

// MARK: - Token writing helper

func fillTokens(_ values: [Int32], into multiArray: MLMultiArray) {
    let pointer = multiArray.dataPointer.bindMemory(to: Int32.self, capacity: multiArray.count)
    let limit = min(values.count, multiArray.count)
    for index in 0..<limit {
        pointer[index] = values[index]
    }
    for index in limit..<multiArray.count {
        pointer[index] = 0
    }
}

// MARK: - Tensor preprocessing helpers

@concurrent
private func packImagesIntoMultiArray(cgImages: [CGImage],
                                      imageSize: Int,
                                      multiArray: MLMultiArray) async throws {
    let channelStride = imageSize * imageSize
    let imageStride = 3 * channelStride
    let bytesPerPixel = 4
    let bytesPerRow = imageSize * bytesPerPixel
    let floatRowBytes = imageSize * MemoryLayout<Float>.stride

    let pointer = multiArray.dataPointer.bindMemory(to: Float.self, capacity: multiArray.count)
    memset(pointer, 0, multiArray.count * MemoryLayout<Float>.stride)
    let pointerAddress = UInt(bitPattern: pointer)

    try await withThrowingTaskGroup(of: Void.self) { group in
        for (idx, cgImage) in cgImages.enumerated() {
            group.addTask {
                try Task.checkCancellation()
                guard let destBase = UnsafeMutablePointer<Float>(bitPattern: pointerAddress) else {
                    throw EmbedderError.imagePreprocessingFailed
                }
                let destination = destBase.advanced(by: idx * imageStride)
                try packSingleImage(
                    cgImage: cgImage,
                    imageSize: imageSize,
                    destination: destination,
                    bytesPerRow: bytesPerRow,
                    floatRowBytes: floatRowBytes,
                    channelStride: channelStride,
                )
            }
        }
        try await group.waitForAll()
    }
}

private func packSingleImage(cgImage: CGImage,
                             imageSize: Int,
                             destination: UnsafeMutablePointer<Float>,
                             bytesPerRow: Int,
                             floatRowBytes: Int,
                             channelStride: Int) throws {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
        data: nil,
        width: imageSize,
        height: imageSize,
        bitsPerComponent: 8,
        bytesPerRow: bytesPerRow,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Big.rawValue,
    ) else {
        throw EmbedderError.imagePreprocessingFailed
    }
    context.interpolationQuality = .high
    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: imageSize, height: imageSize))
    guard let pixelData = context.data else {
        throw EmbedderError.imagePreprocessingFailed
    }

    var alphaScratch = [Float](repeating: 0, count: channelStride)
    let maxFloat: [Float] = [255, 255, 255, 255]
    let minFloat: [Float] = [0, 0, 0, 0]
    let status = maxFloat.withUnsafeBufferPointer { maxPointer in
        minFloat.withUnsafeBufferPointer { minPointer in
            convertARGB8888ToPlanarF(
                sourceData: pixelData,
                width: imageSize,
                height: imageSize,
                sourceRowBytes: bytesPerRow,
                destination: destination,
                destinationRowBytes: floatRowBytes,
                channelStride: channelStride,
                alphaScratch: &alphaScratch,
                maxFloat: maxPointer.baseAddress!,
                minFloat: minPointer.baseAddress!,
            )
        }
    }
    guard status == kvImageNoError else {
        throw EmbedderError.imagePreprocessingFailed
    }
}

private func convertARGB8888ToPlanarF(sourceData: UnsafeMutableRawPointer,
                                      width: Int,
                                      height: Int,
                                      sourceRowBytes: Int,
                                      destination: UnsafeMutablePointer<Float>,
                                      destinationRowBytes: Int,
                                      channelStride: Int,
                                      alphaScratch: inout [Float],
                                      maxFloat: UnsafePointer<Float>,
                                      minFloat: UnsafePointer<Float>) -> vImage_Error {
    var source = vImage_Buffer(
        data: sourceData,
        height: vImagePixelCount(height),
        width: vImagePixelCount(width),
        rowBytes: sourceRowBytes,
    )
    var red = vImage_Buffer(
        data: destination.advanced(by: 0 * channelStride),
        height: vImagePixelCount(height),
        width: vImagePixelCount(width),
        rowBytes: destinationRowBytes,
    )
    var green = vImage_Buffer(
        data: destination.advanced(by: 1 * channelStride),
        height: vImagePixelCount(height),
        width: vImagePixelCount(width),
        rowBytes: destinationRowBytes,
    )
    var blue = vImage_Buffer(
        data: destination.advanced(by: 2 * channelStride),
        height: vImagePixelCount(height),
        width: vImagePixelCount(width),
        rowBytes: destinationRowBytes,
    )
    return alphaScratch.withUnsafeMutableBufferPointer { alphaPointer in
        var alpha = vImage_Buffer(
            data: alphaPointer.baseAddress,
            height: vImagePixelCount(height),
            width: vImagePixelCount(width),
            rowBytes: destinationRowBytes,
        )
        return vImageConvert_ARGB8888toPlanarF(
            &source,
            &alpha,
            &red,
            &green,
            &blue,
            maxFloat,
            minFloat,
            vImage_Flags(kvImageNoFlags),
        )
    }
}
