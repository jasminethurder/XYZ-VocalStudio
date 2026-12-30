import Foundation
import CryptoKit

extension SeparationEngine {
    // 两个固定资源只在首次选择保留和声时获取，校验后存入用户级独立目录。
    private static var karaokeRoot: URL {
        configURL.deletingLastPathComponent().appendingPathComponent("KARA2-1.22.1", isDirectory: true)
    }

    private static let assets = [
        ("UVR_MDXNET_KARA_2.onnx",
         "https://github.com/TRvlvr/model_repo/releases/download/all_public_uvr_models/UVR_MDXNET_KARA_2.onnx",
         "bf32e15105a09c0f7dddd2b67346146334d6f3ecb399ed7638eba2ab07cbf5f4"),
        ("runtime.whl",
         "https://files.pythonhosted.org/packages/48/70/ca2a4d38a5deccd98caa145581becb20c53684f451e89eb3a39915620066/onnxruntime-1.22.1-cp312-cp312-macosx_13_0_universal2.whl",
         "a938d11c0dc811badf78e435daa3899d9af38abee950d87f3ab7430eb5b3cf5a")
    ]

    public static var karaokeInstalled: Bool {
        assets.allSatisfy { FileManager.default.fileExists(atPath: karaokeRoot.appendingPathComponent($0.0).path) }
    }

    private static func prepareAssets() async throws {
        try FileManager.default.createDirectory(at: karaokeRoot, withIntermediateDirectories: true)
        for (filename, source, hash) in assets {
            try Task.checkCancellation()
            let target = karaokeRoot.appendingPathComponent(filename)
            func valid(_ url: URL) -> Bool {
                guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
                return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == hash
            }
            if valid(target) { continue }
            let (tmp, response) = try await URLSession.shared.download(from: URL(string: source)!)
            defer { try? FileManager.default.removeItem(at: tmp) }
            try Task.checkCancellation()
            guard (response as? HTTPURLResponse)?.statusCode == 200, valid(tmp) else {
                throw SeparationError.failed("和声模型下载不完整，请检查网络后再试。")
            }
            try Data(contentsOf: tmp, options: .mappedIfSafe).write(to: target, options: .atomic)
        }
    }

    public static func karaoke(_ mix: AudioData, runtime: SeparationRuntime,
                                progress: @escaping @Sendable (Double) -> Void) async throws -> AudioData {
        guard isValid(runtime) else { throw SeparationError.runtimeNotFound }
        try await prepareAssets()
        try Task.checkCancellation()
        progress(0.02)
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("XYZKaraoke-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }
        let source = work.appendingPathComponent("input.wav")
        let output = work.appendingPathComponent("backing.wav")
        let script = work.appendingPathComponent("karaoke.py")
        let input = mix.stereo().resampled(to: modelSampleRate)
        try AudioFileIO.writeWAV(input, to: source, bitDepth: .float32)
        try karaokeScript.write(to: script, atomically: true, encoding: .utf8)
        try await runPython(runtime: runtime, script: script, workDir: work,
                            arguments: [source.path, output.path, karaokeRoot.path],
                            progress: { progress(0.02 + 0.96 * $0) }, log: nil)
        try Task.checkCancellation()
        let result = try AudioFileIO.read(output)
        guard result.sampleRate == modelSampleRate, result.frameCount == input.frameCount, result.channelCount == 2 else {
            throw SeparationError.failed("和声伴奏的时长或格式不正确。")
        }
        let aligned = result.resampled(to: mix.sampleRate).padded(to: mix.frameCount)
        progress(1)
        return aligned
    }

    static let karaokeScript = #"""
import os, sys, zipfile
from pathlib import Path
source, dest, assets = sys.argv[1:]
if sys.version_info[:2] != (3, 12):
    raise RuntimeError("保留和声需要 Python 3.12 分离环境。")
with zipfile.ZipFile(Path(assets) / 'runtime.whl') as wheel:
    wheel.extractall('runtime')
sys.path.insert(0, str(Path('runtime').resolve()))
import numpy as np
import onnxruntime as ort
import torch
import soundfile as sf
opts = ort.SessionOptions()
opts.intra_op_num_threads = min(8, int(os.environ['XYZ_TORCH_THREADS']))
torch.set_num_threads(2)
session = ort.InferenceSession(str(Path(assets) / 'UVR_MDXNET_KARA_2.onnx'), opts, providers=['CPUExecutionProvider'])
feature = session.get_inputs()[0]
audio, sr = sf.read(source, dtype='float32', always_2d=True)
assert sr == 44100 and audio.shape[1] == 2
# KARA 2 直接输出带伴唱的伴奏谱。保留每个声道的实部和虚部，不向纯伴奏混回整轨人声。
nfft, hop, bins, frames = 5120, 1024, 2048, 256
assert feature.shape[1:] == [4, bins, frames]
size = hop * (frames - 1)
step = size // 2
window = torch.hann_window(nfft)
weight = np.hanning(size).astype(np.float32)
weight[:nfft//2] = weight[-nfft//2:] = 0
length = len(audio)
padded = np.pad(audio.T, ((0,0), (step, size)))
result = np.zeros_like(padded)
norm = np.zeros(padded.shape[1], dtype=np.float32)
for start in range(0, length + step, step):
    end = start + size
    block = torch.from_numpy(padded[:, start:end].copy())
    z = torch.stft(block, nfft, hop, window=window, return_complex=True)
    x = torch.view_as_real(z[:, :bins]).permute(0,3,1,2).reshape(1,4,bins,frames).numpy()
    x[:, :, :3, :] = 0
    # 正反相预测取差，降低分离残留。50% 重叠加窗消除分块边界。
    def predict(t):
        return session.run(None, {feature.name: t})[0]
    y = (predict(x) - predict(-x)) * 0.5
    spec = torch.from_numpy(y).reshape(2,2,bins,frames).permute(0,2,3,1).contiguous()
    z[:, :bins] = torch.view_as_complex(spec)
    z[:, bins:] = 0
    samples = torch.istft(z, nfft, hop, window=window, length=size).numpy()
    result[:, start:end] += samples * weight
    norm[start:end] += weight
    print('PROGRESS', min(1, end / (length + size)), flush=True)
region = slice(step, step + length)
backing = result[:, region] / norm[region]
if not np.isfinite(backing).all():
    raise RuntimeError("和声模型输出异常")
backing *= min(1.065, 0.995 / max(1e-6, float(np.max(np.abs(backing)))))
sf.write(dest, backing.T, sr, subtype='FLOAT')
print('DONE')
"""#
}
