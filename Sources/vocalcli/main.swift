import Foundation
import VocalCore
import VocalDSP
import VocalPitch

// 【C 负责】命令行工具，见 ARCHITECTURE.md 的“vocalcli”一节。

let usage = """
XYZ VocalStudio 命令行工具（与 ARCHITECTURE.md 的“vocalcli”一节一致；中括号里是可选项）

用法：
  vocalcli analyze <vocal.wav> [--notes]
      分析人声：时长、帧数、有声比例、音符数、调性、换气数、activeRMS、耗时（--notes 逐个列出音符）
  vocalcli tune <vocal.wav> <out.wav> [--center 0.55] [--drift 0.14] [--key auto|Ab:major] [--style natural|hard]
                [--breath 4] [--vibrato 1] [--a4 440] [--edit 音符编号:目标 …]
      修音并输出干声，打印修音前后音符中心与目标的平均偏差（音分）。默认参数同默认预设（温润贴耳）
      --edit 12:63 把第 12 个音手动移到 MIDI 63（和在应用里拖动音块一样；编号见 analyze --notes）。
             目标可以带小数（62.5）或写音名（Eb4，C4 = 60）；可以写多次改多个音；打印每个改过的音修音后实测的音高
  vocalcli separate <mix> <outdir> [--fast|--best] [--reference 参照人声.wav]
      人声/伴奏分离（本机 Demucs，不联网），打印进度，输出 vocals.wav、backing.wav
  vocalcli render --vocal <v.wav> [--backing <b.wav>] [--preset id|名字] [--preset-file 预设.json]
                  [--content full|vocal|dry|backing] [--format wav24|wav16|wav32f|m4a] [--keep 范围]
                  [--no-tune] [--no-tone-match] <out.wav|out.m4a>
      完整流程（分析 → 修音 → 混音 → 导出），打印 LUFS / 真峰值 / 耗时
      --keep 0:10-1:05,1:20-2:30 只导出这些片段（秒或 分:秒，和应用里的拆分/删除一样，接缝自动交叉淡化）
  vocalcli process <mix> <outdir> [--preset id|名字] [--preset-file 预设.json] [--fast]
                   [--format wav24|wav16|wav32f|m4a] [--vocal-only] [--no-tone-match]
      一条龙：分离 → 建工程包 → 分析 → 修音 → 渲染导出，最后打印工程包路径（可以用应用打开）。
      --vocal-only：录音里只有人声（清唱 / 干声），跳过分离
  vocalcli measure <file> [更多文件…]
      综合响度、真峰值、采样峰值、时长
  vocalcli presets [--export id]
      列出预设（--export 把一个预设以 JSON 打印出来，改了以后可以用 --preset-file 读入）
  vocalcli tone <vocal.wav> [--tilt dB]
      测量人声的长期平均谱，打印相对校准录音的音色补偿和默认预设修正后的 EQ（--tilt 先人为加一个 4 kHz 高架做测试）
  vocalcli compare <a.wav> <b.wav>
      两个音频的相关系数、信噪比
  vocalcli inspect --vocal <v.wav> [--backing <b.wav>] [--preset id] [--preset-file 预设.json] [--trim dB]
                   [--dump-dry 干声.wav] [--no-tone-match]
      调试（不修音）：各处理环节的增益衰减、分轨响度、干湿比
  vocalcli help
      显示这段说明
"""

func runCLI(_ argv: [String]) async -> Int32 {
    guard let command = argv.first else {
        print(usage)
        return 1
    }
    let rest = Array(argv.dropFirst())
    do {
        switch command {
        case "analyze": try Commands.analyze(rest)
        case "tune": try Commands.tune(rest)
        case "separate": try await PipelineCommands.separate(rest)
        case "render": try PipelineCommands.render(rest)
        case "process": try await PipelineCommands.process(rest)
        case "measure": try Commands.measure(rest)
        case "presets": try Commands.presets(rest)
        case "tone": try Commands.tone(rest)
        case "compare": try Commands.compare(rest)
        case "inspect": try PipelineCommands.inspect(rest)
        case "help", "-h", "--help":
            print(usage)
            return 0
        default:
            FileHandle.standardError.write("不认识的命令：\(command)\n\n".data(using: .utf8)!)
            print(usage)
            return 1
        }
        return 0
    } catch let e as CLIError {
        FileHandle.standardError.write("错误：\(e.message)\n".data(using: .utf8)!)
        if e.showUsage { print(usage) }
        return 1
    } catch {
        FileHandle.standardError.write("错误：\(error.localizedDescription)\n".data(using: .utf8)!)
        return 1
    }
}

// 输出被管道接收时也按行刷新，方便看进度
setvbuf(stdout, nil, _IOLBF, 0)
let exitCode = await runCLI(Array(CommandLine.arguments.dropFirst()))
exit(exitCode)
