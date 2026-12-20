import Foundation
import VocalDSP

// 【C 负责】人声/伴奏分离：调用本机已有的 Demucs（htdemucs）Python 环境，不联网、不下载任何东西。
// 查找顺序：
//   1. ~/Library/Application Support/XYZ VocalStudio/Separator/runtime.json（SeparationRuntime）
//   2. 自动搜索 ~/Documents/Codex/*/*/work/ 下的 env/bin/python + demsep/ + models/hub/checkpoints/*.th
// Python 脚本内嵌在 Swift 里（运行时写到临时目录），通过标准输出逐行报告 “PROGRESS 0.42”，结束时 “DONE”。
// 输出：vocals（立体声）与 backing = 原混音 − vocals（立体声，保证 vocals + backing 精确等于原混音）。
// 模型要求 44.1 kHz：输入先重采样到 44.1 kHz，结果再重采样回原采样率。

public struct SeparationRuntime: Codable, Equatable, Sendable {
    public var pythonPath: String        // python 可执行文件
    public var pythonPaths: [String]     // 追加到 PYTHONPATH 的目录（例如 demsep/、site-packages/）
    public var modelPath: String         // htdemucs 权重 .th 文件

    public init(pythonPath: String, pythonPaths: [String], modelPath: String) {
        self.pythonPath = pythonPath
        self.pythonPaths = pythonPaths
        self.modelPath = modelPath
    }
}

public enum SeparationQuality: String, Codable, CaseIterable, Sendable {
    case fast, best
    public var displayName: String { self == .fast ? "快速" : "高质量（慢一倍）" }
    public var shifts: Int { self == .fast ? 1 : 2 }
}

public enum SeparationError: LocalizedError {
    case runtimeNotFound
    case failed(String)
    case cancelled
    public var errorDescription: String? {
        switch self {
        case .runtimeNotFound: return "没有找到人声分离引擎（Demucs）。可以改为“只有人声”导入，或分别导入人声和伴奏。"
        case .failed(let s): return "人声分离失败：\(s)"
        case .cancelled: return "已取消人声分离"
        }
    }
}

public enum SeparationEngine {
    public static var configURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("XYZ VocalStudio/Separator/runtime.json")
    }

    /// 模型的采样率
    public static let modelSampleRate: Double = 44100

    // MARK: - 查找运行环境

    public static func locateRuntime() -> SeparationRuntime? {
        // 界面可能频繁询问（例如在视图里），结果缓存几秒；缓存的文件都还在才复用
        if let cached = RuntimeCache.shared.get(), isValid(cached) { return cached }
        let found = locateRuntimeUncached()
        RuntimeCache.shared.set(found)
        return found
    }

    /// 把运行环境写进 runtime.json（以后优先使用）
    public static func saveRuntimeConfig(_ runtime: SeparationRuntime) throws {
        let url = configURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try e.encode(runtime).write(to: url, options: .atomic)
        RuntimeCache.shared.clear()
    }

    static func locateRuntimeUncached() -> SeparationRuntime? {
        let fm = FileManager.default
        // 1. 配置文件
        if let data = try? Data(contentsOf: configURL),
           let rt = try? JSONDecoder().decode(SeparationRuntime.self, from: data),
           isValid(rt) {
            return rt
        }
        // 2. ~/Documents/Codex/*/*/work/（新的日期优先）
        let codex = fm.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Codex", isDirectory: true)
        guard let level1 = try? fm.contentsOfDirectory(atPath: codex.path) else { return nil }
        for d1 in level1.sorted(by: >) where !d1.hasPrefix(".") {
            let dir1 = codex.appendingPathComponent(d1, isDirectory: true)
            guard let level2 = try? fm.contentsOfDirectory(atPath: dir1.path) else { continue }
            for d2 in level2.sorted() where !d2.hasPrefix(".") {
                let work = dir1.appendingPathComponent(d2, isDirectory: true).appendingPathComponent("work", isDirectory: true)
                if let rt = runtime(inWorkDir: work) { return rt }
            }
        }
        return nil
    }

    /// 检查一个 work 目录里是否有完整的 Demucs 环境
    static func runtime(inWorkDir work: URL) -> SeparationRuntime? {
        let fm = FileManager.default
        let python = work.appendingPathComponent("env/bin/python")
        let demsep = work.appendingPathComponent("demsep", isDirectory: true)
        let ckptDir = work.appendingPathComponent("models/hub/checkpoints", isDirectory: true)
        guard fm.isExecutableFile(atPath: python.path),
              fm.fileExists(atPath: demsep.appendingPathComponent("demucs").path),
              let ckpts = try? fm.contentsOfDirectory(atPath: ckptDir.path) else { return nil }
        for name in ckpts.sorted() where name.hasSuffix(".th") {
            let model = ckptDir.appendingPathComponent(name)
            if let attrs = try? fm.attributesOfItem(atPath: model.path),
               let size = attrs[.size] as? NSNumber, size.intValue > 1_000_000 {
                return SeparationRuntime(pythonPath: python.path, pythonPaths: [demsep.path], modelPath: model.path)
            }
        }
        return nil
    }

    static func isValid(_ rt: SeparationRuntime) -> Bool {
        let fm = FileManager.default
        return fm.isExecutableFile(atPath: rt.pythonPath)
            && fm.fileExists(atPath: rt.modelPath)
            && rt.pythonPaths.allSatisfy { fm.fileExists(atPath: $0) }
    }

    // MARK: - 分离

    /// 输入任意采样率/声道的混音，返回与输入同采样率、同长度的人声和伴奏（立体声）
    public static func separate(_ mix: AudioData, runtime: SeparationRuntime, quality: SeparationQuality = .best,
                                progress: @escaping @Sendable (Double) -> Void) async throws -> (vocals: AudioData, backing: AudioData) {
        try await separate(mix, runtime: runtime, quality: quality, progress: progress, log: nil)
    }

    /// 同上，log 会收到子进程报告的信息（例如 “DEVICE mps” 表示用上了 GPU）
    public static func separate(_ mix: AudioData, runtime: SeparationRuntime, quality: SeparationQuality,
                                progress: @escaping @Sendable (Double) -> Void,
                                log: (@Sendable (String) -> Void)?) async throws -> (vocals: AudioData, backing: AudioData) {
        guard mix.frameCount > 0, mix.sampleRate > 0 else { throw AudioFileError.empty }
        guard isValid(runtime) else { throw SeparationError.runtimeNotFound }
        try Task.checkCancellation()

        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("XYZVocalStudio-sep-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        // 1. 准备 44.1 kHz 立体声输入
        progress(0)
        let stereoMix = mix.stereo()
        let modelInput: AudioData
        if stereoMix.sampleRate == modelSampleRate {
            modelInput = stereoMix
        } else {
            modelInput = AudioData(channels: stereoMix.channels.map { Resampler.resample($0, from: stereoMix.sampleRate, to: modelSampleRate) },
                                   sampleRate: modelSampleRate)
        }
        let inURL = work.appendingPathComponent("input.wav")
        let outURL = work.appendingPathComponent("vocals.wav")
        let scriptURL = work.appendingPathComponent("xyz_separate.py")
        try AudioFileIO.writeWAV(modelInput, to: inURL, bitDepth: .float32)
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        progress(0.02)
        try Task.checkCancellation()

        // 2. 运行 Python
        let overlap = quality == .best ? 0.4 : 0.25
        try await runPython(runtime: runtime, script: scriptURL, workDir: work,
                            arguments: [inURL.path, outURL.path, runtime.modelPath, String(quality.shifts), String(overlap)],
                            progress: { p in progress(0.02 + 0.93 * min(max(p, 0), 1)) }, log: log)
        try Task.checkCancellation()

        // 3. 读回人声，转回原采样率并对齐长度
        guard fm.fileExists(atPath: outURL.path) else { throw SeparationError.failed("分离程序没有输出结果") }
        var vocals = try AudioFileIO.read(outURL).stereo()
        if vocals.sampleRate != mix.sampleRate {
            vocals = AudioData(channels: vocals.channels.map { Resampler.resample($0, from: vocals.sampleRate, to: mix.sampleRate) },
                               sampleRate: mix.sampleRate)
        }
        vocals = vocals.padded(to: mix.frameCount)
        progress(0.97)

        // 4. 伴奏 = 原混音 − 人声（在原采样率上相减，保证精确相加还原）
        var backingChannels = stereoMix.channels
        for c in 0..<2 {
            let v = vocals.channels[c]
            backingChannels[c].withUnsafeMutableBufferPointer { b in
                v.withUnsafeBufferPointer { vp in
                    for i in 0..<b.count { b[i] -= vp[i] }
                }
            }
        }
        let backing = AudioData(channels: backingChannels, sampleRate: mix.sampleRate)
        progress(1)
        return (vocals, backing)
    }

    // MARK: - 子进程

    /// 性能核数量（Apple 芯片的 P 核），拿不到就用总核数的一半
    static func performanceCoreCount() -> Int {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &value, &size, nil, 0) == 0, value > 0 { return Int(value) }
        return max(1, ProcessInfo.processInfo.activeProcessorCount / 2)
    }

    private static func runPython(runtime: SeparationRuntime, script: URL, workDir: URL, arguments: [String],
                                  progress: @escaping @Sendable (Double) -> Void,
                                  log: (@Sendable (String) -> Void)?) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: runtime.pythonPath)
        process.arguments = ["-u", script.path] + arguments
        process.currentDirectoryURL = workDir

        let threads = String(performanceCoreCount())
        var env: [String: String] = [:]
        let inherited = ProcessInfo.processInfo.environment
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL"] {
            if let v = inherited[key] { env[key] = v }
        }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PYTHONPATH"] = runtime.pythonPaths.joined(separator: ":")
        env["PYTHONNOUSERSITE"] = "1"
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"
        env["OMP_NUM_THREADS"] = threads
        env["MKL_NUM_THREADS"] = threads
        env["VECLIB_MAXIMUM_THREADS"] = threads
        env["XYZ_TORCH_THREADS"] = threads
        env["PYTORCH_ENABLE_MPS_FALLBACK"] = "1"
        env["TQDM_DISABLE"] = "1"
        process.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        process.standardInput = FileHandle.nullDevice

        let collector = OutputCollector(progress: progress, log: log)
        // 两个后台线程阻塞读取输出，直到管道关闭（进程结束）
        let readers = DispatchGroup()
        for (handle, isOut) in [(outPipe.fileHandleForReading, true), (errPipe.fileHandleForReading, false)] {
            readers.enter()
            DispatchQueue.global(qos: .utility).async {
                while true {
                    let data = handle.availableData
                    if data.isEmpty { break }
                    if isOut { collector.feedStdout(data) } else { collector.feedStderr(data) }
                }
                readers.leave()
            }
        }

        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Int32, Error>) in
                process.terminationHandler = { p in cont.resume(returning: p.terminationStatus) }
                do {
                    try process.run()
                    // 启动前一刻被取消的话，onCancel 那时还没有进程可停，这里补上
                    if Task.isCancelled { process.terminate() }
                } catch {
                    process.terminationHandler = nil
                    // 进程没启动：关掉写端让读线程结束
                    try? outPipe.fileHandleForWriting.close()
                    try? errPipe.fileHandleForWriting.close()
                    cont.resume(throwing: SeparationError.failed("无法启动 Python（\(error.localizedDescription)）"))
                }
            }
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        // 等读线程把剩余输出读完（最多 5 秒）
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                _ = readers.wait(timeout: .now() + 5)
                cont.resume()
            }
        }
        collector.flush()

        if Task.isCancelled { throw SeparationError.cancelled }
        if process.terminationReason == .uncaughtSignal {
            throw SeparationError.failed("分离程序被中断（信号 \(status)）\n" + collector.stderrTail(lines: 20))
        }
        if status != 0 {
            let tail = collector.stderrTail(lines: 20)
            throw SeparationError.failed("Python 退出码 \(status)" + (tail.isEmpty ? "" : "\n" + tail))
        }
        if !collector.sawDone {
            throw SeparationError.failed("分离程序没有正常结束\n" + collector.stderrTail(lines: 20))
        }
    }

    /// 逐行解析子进程输出（读取回调在后台线程，内部加锁）
    private final class OutputCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var outBuffer = Data()
        private var errText = ""
        private(set) var sawDone = false
        private var lastProgress = -1.0
        private let progress: @Sendable (Double) -> Void
        private let log: (@Sendable (String) -> Void)?

        init(progress: @escaping @Sendable (Double) -> Void, log: (@Sendable (String) -> Void)?) {
            self.progress = progress
            self.log = log
        }

        func feedStdout(_ data: Data) {
            var lines: [String] = []
            lock.lock()
            outBuffer.append(data)
            while let nl = outBuffer.firstIndex(of: 0x0A) {
                let lineData = outBuffer[outBuffer.startIndex..<nl]
                outBuffer.removeSubrange(outBuffer.startIndex...nl)
                lines.append(String(decoding: lineData, as: UTF8.self))
            }
            lock.unlock()
            for l in lines { handle(l) }
        }

        func feedStderr(_ data: Data) {
            lock.lock()
            errText += String(decoding: data, as: UTF8.self)
            if errText.count > 64_000 { errText = String(errText.suffix(32_000)) }
            lock.unlock()
        }

        func flush() {
            lock.lock()
            let rest = outBuffer
            outBuffer = Data()
            lock.unlock()
            if !rest.isEmpty { handle(String(decoding: rest, as: UTF8.self)) }
        }

        private func handle(_ raw: String) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { return }
            if line.hasPrefix("PROGRESS ") {
                // 只往前走（GPU 失败改用 CPU 重算时，进度停在原处等 CPU 追上来）
                if let v = Double(line.dropFirst(9).trimmingCharacters(in: .whitespaces)), v.isFinite {
                    lock.lock()
                    let forward = v > lastProgress
                    if forward { lastProgress = v }
                    lock.unlock()
                    if forward { progress(v) }
                }
            } else if line == "DONE" {
                lock.lock(); sawDone = true; lock.unlock()
                log?(line)
            } else {
                log?(line)
            }
        }

        func stderrTail(lines n: Int) -> String {
            lock.lock()
            let text = errText
            lock.unlock()
            let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
            return lines.suffix(n).joined(separator: "\n")
        }
    }

    /// locateRuntime 的短时缓存
    private final class RuntimeCache: @unchecked Sendable {
        static let shared = RuntimeCache()
        private let lock = NSLock()
        private var value: SeparationRuntime?
        private var hasValue = false
        private var time = Date.distantPast

        func get() -> SeparationRuntime? {
            lock.lock(); defer { lock.unlock() }
            guard hasValue, Date().timeIntervalSince(time) < 10 else { return nil }
            return value
        }

        func set(_ v: SeparationRuntime?) {
            lock.lock(); defer { lock.unlock() }
            value = v
            hasValue = v != nil
            time = Date()
        }

        func clear() {
            lock.lock(); defer { lock.unlock() }
            value = nil
            hasValue = false
        }
    }

    // MARK: - 内嵌 Python 脚本

    static let script = #"""
# XYZ VocalStudio 人声分离脚本（运行时由应用写出，用本机已有的 Demucs，不联网）
# 参数：输入 wav（44.1 kHz 立体声 float）、输出人声 wav、模型 .th、shifts、overlap
# 标准输出：PROGRESS 0.xx / DEVICE xxx / DONE；错误写到标准错误。
import os, sys, random, traceback

def main():
    inp, out, model_path = sys.argv[1], sys.argv[2], sys.argv[3]
    shifts = max(1, int(sys.argv[4]))
    overlap = float(sys.argv[5])
    threads = int(os.environ.get('XYZ_TORCH_THREADS', '4'))

    import numpy as np
    import soundfile as sf
    import torch
    torch.set_num_threads(max(1, threads))
    from demucs.states import load_model
    import demucs.apply as dapply

    random.seed(85)
    torch.manual_seed(85)
    print('PROGRESS 0.01', flush=True)

    pkg = torch.load(model_path, map_location='cpu', weights_only=False)
    model = load_model(pkg).eval()
    if int(model.samplerate) != 44100:
        raise RuntimeError('模型采样率不是 44100：%s' % model.samplerate)
    if 'vocals' not in model.sources:
        raise RuntimeError('模型里没有人声轨：%s' % (model.sources,))
    print('PROGRESS 0.04', flush=True)

    a, sr = sf.read(inp, dtype='float32', always_2d=True)
    if int(sr) != 44100:
        raise RuntimeError('输入采样率不是 44100：%s' % sr)
    audio = torch.from_numpy(np.ascontiguousarray(a.T))
    if audio.shape[0] == 1:
        audio = audio.repeat(2, 1)
    elif audio.shape[0] > 2:
        audio = audio[:2]
    ref = audio.mean(dim=0)
    mu = ref.mean()
    amp = ref.std()
    if not torch.isfinite(amp) or float(amp) < 1e-8:
        amp = torch.tensor(1.0)
    x = (audio - mu) / amp

    # 进度：替换 demucs.apply 里的 tqdm，每算完一段报告一次
    state = {'pass': 0}
    lo, hi = 0.05, 0.97

    class Progress:
        def __init__(self, iterable, **kwargs):
            self.items = list(iterable)
        def __iter__(self):
            k = min(state['pass'], shifts - 1)
            state['pass'] += 1
            n = max(1, len(self.items))
            for i, item in enumerate(self.items):
                yield item
                frac = (k + (i + 1) / n) / shifts
                print('PROGRESS %.4f' % (lo + (hi - lo) * frac), flush=True)
        def __len__(self):
            return len(self.items)

    class TqdmShim:
        tqdm = Progress
    dapply.tqdm = TqdmShim

    def run(device):
        state['pass'] = 0
        with torch.inference_mode():
            res = dapply.apply_model(model, x[None], shifts=shifts, split=True, overlap=overlap,
                                     progress=True, device=device, num_workers=0)[0]
        res = res.to('cpu')
        if not torch.isfinite(res).all():
            raise RuntimeError('结果里有无效数值（%s）' % device)
        return res

    device = 'cpu'
    try:
        if os.environ.get('XYZ_DEVICE', 'auto') != 'cpu' and torch.backends.mps.is_available():
            device = 'mps'
    except Exception:
        device = 'cpu'
    print('DEVICE %s' % device, flush=True)
    try:
        sep = run(device)
    except Exception as e:
        if device == 'cpu':
            raise
        print('GPU（mps）分离失败，改用 CPU：%s' % e, file=sys.stderr, flush=True)
        model.to('cpu')
        device = 'cpu'
        print('DEVICE cpu', flush=True)
        sep = run('cpu')

    vocals = sep[model.sources.index('vocals')] * amp + mu
    v = vocals.numpy().T.astype(np.float32)
    sf.write(out, v, 44100, subtype='FLOAT')
    print('PROGRESS 1.0', flush=True)
    print('DONE', flush=True)

if __name__ == '__main__':
    try:
        main()
    except BaseException as e:
        traceback.print_exc(file=sys.stderr)
        sys.stderr.flush()
        sys.exit(1)
"""#
}
