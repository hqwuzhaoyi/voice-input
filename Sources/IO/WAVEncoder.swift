import Foundation

/// Encodes raw signed 16-bit little-endian PCM samples into a standard 44-byte RIFF/WAVE container.
enum WAVEncoder {
    /// Prepends a 44-byte RIFF/WAVE PCM16 header to `pcmData`.
    static func encodePCM16(pcmData: Data, sampleRate: Int, channels: Int = 1) -> Data {
        let safeChannels = max(1, channels)
        let safeSampleRate = max(1, sampleRate)
        let bitsPerSample = 16
        let bytesPerSample = bitsPerSample / 8
        let blockAlign = safeChannels * bytesPerSample
        let byteRate = safeSampleRate * blockAlign
        let dataSize = UInt32(clamping: pcmData.count)
        let chunkSize = UInt32(clamping: 36 + Int(dataSize))

        var output = Data(capacity: 44 + pcmData.count)
        output.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLittleEndian(chunkSize, to: &output)
        output.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        output.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLittleEndian(UInt32(16), to: &output)           // PCM subchunk size
        appendLittleEndian(UInt16(1), to: &output)            // AudioFormat = 1 (PCM)
        appendLittleEndian(UInt16(clamping: safeChannels), to: &output)
        appendLittleEndian(UInt32(clamping: safeSampleRate), to: &output)
        appendLittleEndian(UInt32(clamping: byteRate), to: &output)
        appendLittleEndian(UInt16(clamping: blockAlign), to: &output)
        appendLittleEndian(UInt16(bitsPerSample), to: &output)
        output.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLittleEndian(dataSize, to: &output)
        output.append(pcmData)
        return output
    }

    private static func appendLittleEndian<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { bytes in
            data.append(contentsOf: bytes)
        }
    }
}
