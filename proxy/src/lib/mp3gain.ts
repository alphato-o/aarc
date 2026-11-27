/// Lossless MP3 loudness shift: adds `steps` (1.5 dB each) to every granule's
/// global_gain. No re-encode, so the bitrate floor is untouched. Returns the
/// input unchanged if the stream is not plain MPEG-1 Layer III without CRC.
const BITRATES = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0];
const RATES = [44100, 48000, 32000, 0];

export function shiftMp3Gain(input: ArrayBuffer, steps: number): ArrayBuffer {
    if (!steps) return input;
    const b = new Uint8Array(input.slice(0));
    let i = 0;
    if (b.length > 10 && b[0]! === 0x49 && b[1]! === 0x44 && b[2]! === 0x33) {
        i = 10 + ((b[6]! & 0x7f) << 21 | (b[7]! & 0x7f) << 14 | (b[8]! & 0x7f) << 7 | (b[9]! & 0x7f));
    }
    let frames = 0;
    while (i + 4 < b.length) {
        if (b[i]! !== 0xff || (b[i + 1]! & 0xe0) !== 0xe0) { i++; continue; }
        const version = (b[i + 1]! >> 3) & 3, layer = (b[i + 1]! >> 1) & 3, noCrc = b[i + 1]! & 1;
        const bitrate = BITRATES[b[i + 2]! >> 4]!, rate = RATES[(b[i + 2]! >> 2) & 3]!;
        if (version !== 3 || layer !== 1 || !noCrc || !bitrate || !rate) return input;
        const padding = (b[i + 2]! >> 1) & 1;
        const mono = (b[i + 3]! >> 6) === 3;
        const len = Math.floor(144000 * bitrate / rate) + padding;
        if (i + len > b.length) break;
        const side = i + 4;
        const channels = mono ? 1 : 2;
        const base = mono ? 18 : 20;
        for (let g = 0; g < 2; g++) {
            for (let c = 0; c < channels; c++) {
                const bit = base + (g * channels + c) * 59 + 21;
                const cur = readBits(b, side, bit, 8);
                writeBits(b, side, bit, 8, Math.max(0, Math.min(255, cur + steps)));
            }
        }
        frames++;
        i += len;
    }
    return frames ? b.buffer : input;
}

function readBits(b: Uint8Array, base: number, bit: number, n: number): number {
    let v = 0;
    for (let k = 0; k < n; k++) {
        const p = bit + k;
        v = (v << 1) | ((b[base + (p >> 3)]! >> (7 - (p & 7))) & 1);
    }
    return v;
}

function writeBits(b: Uint8Array, base: number, bit: number, n: number, v: number): void {
    for (let k = 0; k < n; k++) {
        const p = bit + k, byte = base + (p >> 3), mask = 1 << (7 - (p & 7));
        b[byte] = ((v >> (n - 1 - k)) & 1) ? (b[byte]! | mask) : (b[byte]! & ~mask);
    }
}
