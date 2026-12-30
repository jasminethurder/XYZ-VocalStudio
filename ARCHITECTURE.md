# XYZ VocalStudio · 架构与分工

> 这份文档原本是开发时分给多个编码代理的任务说明，所以里面有“负责人”“最终报告”之类的分工约定。模块划分、实时安全和质量要求仍然有效；提到的测试素材和偏好参考都在本机，不在仓库里。

一个给自己用的 macOS 人声修音 + 混音软件：导入唱歌录音（可以是带伴奏的混音）→ 分离人声/伴奏 → 修音（音准）→ 音色（EQ 频响曲线）→ 动态（压缩/齿音/刺耳/轻声提升/颗粒）→ 空间（近场房间/主混响/延迟）→ 混音（伴奏让位、响度标准化、真峰值限幅）→ 导出。
用户是普通唱歌爱好者，界面全中文、每个参数都有一句白话说明。用户之前的听感偏好见 `docs/偏好参考-*.md`（“温润贴耳”“流行柔润”；本机资料，不在仓库里），这两个是内置预设的依据。

## 总原则

- 纯 Swift Package，`swift-tools-version:5.9`，Swift 5 语言模式，macOS 14+，只用 Apple 自带框架（Foundation、Accelerate、AVFoundation、SwiftUI、AppKit、os）。**不加第三方框架依赖。** 音频处理在本机完成。在线曲库和歌词查询由用户点歌或搜索触发，另有 GitHub 更新检查。
- 公开 API 以 `Sources/` 里现有骨架的签名为准。**不要修改已有的公开签名**（可以新增类型/方法/参数带默认值的重载）。确实需要改时，在最终报告里写明原因，不要擅自改别人负责的文件。
- **只编辑自己负责的文件**（见下表），可以在自己的目录里新增文件。测试放在对应的 `Tests/<Target>Tests/` 下，文件名带自己的前缀（如 `A1_LoudnessTests.swift`），不要动 `Placeholder.swift`。
- 实时安全（VocalDSP 里所有 `process`/`update` 以及 MixEngine）：音频线程上不分配内存（不创建数组、不 append、不捕获闭包、不用 String）、不加阻塞锁（只用 `OSAllocatedUnfairLock.withLockIfAvailable` 这种 tryLock）、不打日志、不抛错。缓冲区在 init 里按 `maxBlockSize` 预分配（`UnsafeMutablePointer`），类用 `final`。参数变化要平滑（增益用一阶平滑，滤波器换系数保留状态），不能爆音。
- 数值：内部用 Float 处理样本，滤波器状态和系数计算可用 Double。任何输出都不能出现 NaN/Inf（在测试里检查）。
- 中文注释即可；用户可见字符串全中文。

## 录音室（2.1）

- `SingingRoom` 管理曲库、试听、录音和保存状态。录音室与混音工程互斥。录音期间不会被文件拖入、外部打开、应用更新打断。
- `SongLibrary` 合并网易云音乐与伴奏之家的曲目，按来源和 ID 去重。BackingCatalog 仅解析公开搜索表格和网页试听播放器，限定域名和路径。仅跟随白名单 HTTPS 跳转。伴奏先检查时长并转为 48 kHz 双声道 WAV，再开始录音。网络异常不影响本地录音。
- `SongLyrics` 解析逐行和增强 LRC。歌词偏移只影响显示和点击跳转。补录区间对应原始伴奏时间轴。
- `StudioInput` 通过仅启用输入总线的 AUHAL 绑定麦克风。独立的播放引擎绑定耳机，不打开 inputNode，也不修改全局默认设备。干声使用 host time 对齐播放时间。试音只保留电平，录音使用预分配缓冲，耳返经限长环形缓冲和独立混响输出。
- `LocalBacking` 用临时目录原子提交 backing.wav 和 info.json，存放来源、模式、波形与歌词校时。按在线音源 ID 或本地 PCM 指纹配对，切换只替换未录音的工作副本。
- `SeparationEngine.karaoke` 在本机用 KARA 2 处理 44.1 kHz 双声道音频，正反相预测、分块加窗重叠后转回原始帧数。首次使用只获取模型及执行库，校验固定 SHA-256 后再加载。纯伴奏仍用 Demucs 高质量模式。
- `RecordingDraft` 用 recording.json、backing.wav、可选的 shifted.wav 和各版 take-N.wav 记录可恢复草稿。完成后走 `AppState.importSeparateTracks`，工程自带双轨音频，不依赖草稿或在线地址。老工程格式不变。

## 节奏修正（2.2）

- `TimingReference` 从对齐的原曲和伴奏之差获取参考人声。曲库连同伴奏保存 `reference.wav` 和 `timing.json`，录音草稿只复制分析结果。进入混音时按变调量调整参考音高。已有工程可另选曲库参考、干声或同版原曲。
- `TimingMatcher` 从起音差估计整体偏移，按音高、时长和起音位置做有序的一对一匹配，允许跳过音符。`Project.timing` 是可选字段，记录参考、匹配、强度、手调位置和显示状态。手调使用绝对秒数，重新匹配时保留。
- `TimingMap` 固定音频两端，优先满足手调并限制局部伸缩比例。音高编辑器和离线渲染共享这条时间映射。`VocalTuner.render` 在音准处理后用 WSOLA 拉伸单声道人声，音准和节奏可独立关闭。试听、工程重开、导出和命令行共用同一套处理。
- `TimingTests` 覆盖抢拍拖拍、伸缩、撤销、保存重开、导出和录音草稿转混音。运行 `--view pitch-editor-selftest` 检查拖动手势，`--view timing-editor` 查看带参考的编辑器示例。

## 编译与测试（多个代理同时工作，必须用自己的构建目录）

```bash
cd XYZ-VocalStudio
swift build --scratch-path .build-<你的代号> --target VocalDSP          # 只编译自己的模块
swift test  --scratch-path .build-<你的代号> --filter VocalDSPTests      # 只跑自己的测试
swift build --scratch-path .build-<你的代号> -c release --product vocalcli
```

别人正在改的文件可能暂时编译不过：如果错误出在不归你管的文件里，等 1–2 分钟再试（`sleep 60`），不要去改。性能测试用 `-c release`。

## 测试素材（只读，不要修改或移动）

目录 `TestAudio/work/`（本机素材，不在仓库里，见下面的说明；都是 44.1 kHz，约 95 秒，同一首抒情流行歌，降 A 大调）：

| 文件 | 内容 |
| --- | --- |
| `full32.wav` | 原始录音（人声+伴奏混在一起，立体声 32 位浮点） |
| `vocals.wav` | Demucs 分离出的人声（立体声 float） |
| `rest.wav` | 伴奏 = 原始 − 人声（立体声 float） |
| `Vocal.wav` | 单声道人声（×0.65，24 位），之前修音的输入 |
| `Vocal-refined2.wav` | 之前用 PitchNet（早先试过的另一套修音工具）修音后的单声道人声（24 位），可以当作“修得不错”的参照 |
| `mellow-vox.wav` | 用户最喜欢的“温润贴耳版”处理后人声（单声道 float，混响前后不详），可作音色参照 |
| `popB-vox.wav` | “流行柔润版”处理后人声 |

读 WAV 可以用 AVFoundation（`AVAudioFile`）。临时输出写到 `LocalTestAudio.scratchDir`（系统临时目录下的 `XYZVocalStudioTests/`）里自己的子目录。

素材位置：每个测试目标里都有一份 `LocalTestAudio.swift`。默认从仓库根目录的 `TestAudio/` 读（`work/`、`outputs/`、`fixtures/`，可以是指向别处的链接，已写进 .gitignore），也可以用环境变量 `VOCALSTUDIO_TEST_AUDIO` 指定。找不到素材的测试会跳过。

## 模块与负责人

| 代号 | 负责文件 | 内容 |
| --- | --- | --- |
| A1 | `Sources/VocalDSP/{Biquad,ParametricEQ,Dynamics,Saturation,Limiter,Loudness,Resampler,SpectrumAnalyzer}.swift` | 基础 DSP 积木 |
| A2 | `Sources/VocalDSP/{Reverb,Delay,VocalChain,BackingProcessor,MasterProcessor,MixEngine}.swift` | 混响、延迟、通道组装、混音引擎 |
| B1 | `Sources/VocalPitch/{PitchDetector,NoteSegmenter,KeyDetector,BreathDetector,VocalAnalyzer}.swift` | 音高检测、音符切分、调性、换气 |
| B2 | `Sources/VocalPitch/{PitchCorrector,PSOLA,VocalTuner}.swift` | 修音曲线、PSOLA 重合成 |
| C | `Sources/VocalCore/{AudioFileIO,ProjectPackage,Presets,Separation,MixRenderer}.swift`、`Sources/vocalcli/` | 文件、工程、预设、人声分离、离线渲染、命令行 |
| D | `Sources/VocalStudio/{App,AppState,PlaybackEngine,ContentView}.swift` 及新增的外壳视图（时间线概览、播放条、工具栏、欢迎页、导出面板等） | 应用外壳 |
| E | `Sources/VocalStudio/{PitchEditorView,PitchInspectorView}.swift` 及新增的 `PitchEditor*.swift` | 音高编辑器 |
| F | `Sources/VocalStudio/{InspectorView,EQEditorView,MetersView}.swift` 及新增的 `Inspector*.swift`/`EQ*.swift`/`Effect*.swift` | 检查器各页、频响曲线、表头 |

`Settings.swift`、`Types.swift`、`AudioData.swift`、`Project.swift`、`WaveformOverview.swift`、`Components.swift` 是共享定义，由总负责人维护；需要改就在报告里提。

## 各模块要点

### VocalDSP（A1/A2）
- 处理顺序见 `VocalChainSettings` 注释：inputTrim → 低切 → 底噪压低（`NoiseGate`，向下扩展器，Dynamics.swift）→ 轻声提升 → 压缩 → 齿音 → 刺耳 → EQ → 颗粒 → 音量/声像。底噪压低按 5 ms RMS 逐样本检测，3 dB 回差 + 保持时间，衰减快起慢放，表头写进 `MixMeters.noiseGateGRDb`；关着时与没有它时逐样本相同。内置预设除“原声自然”外都开（阈值 −50 dBFS、比例 3、最多压 20 dB、保持 80 ms、释放 150 ms；贴耳清晰 3.5/22 dB，KTV 最多 18 dB，电音 4/24 dB）。旧工程/旧“我的预设”里没有这个字段，按关闭读入。湿声（room/reverb/delay）从干声（EQ/颗粒之后、音量之前）取，`levelDb` 是相对干声的电平，避让量 = 活动度 × duckingDb（平滑）。
- 活动度 `ActivityDetector`：inputTrim 之后的信号包络，-42 dBFS→0、-26 dBFS→1（inputTrim 会把歌唱段平均电平定在约 -20 dBFS）。
- `MixEngine.process` 在 frameCount > maxBlockSize 时内部分块；bypass（A/B 原声）时不经过任何人声/伴奏效果，只做 inputTrim、相加、乘 bypassGain、过限幅器。
- 母带：makeupGain（平滑）→ Limiter（真峰值 ≤ ceilingDbTP）→ 安全软削波（只在 > 0 dBFS 时起作用）。
- 质量要求：EQ 响应函数与实际处理一致（误差 < 0.1 dB）；压缩器静态曲线正确；混响 RT60 与设定误差 < 20%、无明显金属振铃、尾巴平滑；限幅器输出真峰值 ≤ ceiling + 0.1 dB；响度表通过 EBU 3341 正弦测试（±0.1 LU）；重采样 44.1k↔48k 往返误差 < -80 dB；所有处理器在参数快速变化时不产生 > -40 dBFS 的瞬态杂声。
- 性能：release 下 MixEngine 处理 95 秒立体声（全部效果开启、两个混响）< 3 秒。
- 块大小无关性：轻声提升（Leveler）和颗粒（Saturation）按“从每次调用开头算起的 16 样本小段”工作，所以只有每次调用的帧数是 16 的倍数时，结果才与分块方式无关。调用方都满足：导出 4096 帧，试听由 `PlaybackRenderContext` 固定按 256 帧调用 MixEngine 再按声卡要的帧数拷出去（试听与导出逐样本一致，由 `R1_PlaybackTests` 守着）。
- **debug 构建下 DSP 达不到实时**（-Onone，512 帧块平均 2 ms 以上，95 秒导出约 40 秒）。试听、性能测试、交给用户的应用一律用 release（`scripts/build-app.sh`、`-c release`）。

### VocalPitch（B1/B2）
- 帧约定、数据类型见 `Types.swift`。hop = 256 @44.1k。
- 音高检测在测试素材 `Vocal.wav` 上应该稳定（没有大量八度跳变），整首约 200–300 个音符（之前 PitchNet 切出 259 个），调性识别结果应为降 A 大调（tonic = 8, major）。
- 修音（自然模式）思路类似 Melodyne 的 Pitch Center / Pitch Drift：center 把每个音的平均音高往目标拉，drift 拉平音内慢速跑调，颤音、起音滑音、尾音保留。
- PSOLA：比例 = 1 的地方逐样本还原；合成正弦/锯齿测试信号移调后音高误差 < 5 音分；真实人声修音后用 PitchDetector 重新测，音符中心与目标的平均偏差明显变小（center=1 时 < 10 音分），且没有爆音（相邻样本差值不出现异常尖峰）。
- 性能：release 下 95 秒人声完整分析 < 3 秒，修音渲染 < 1.5 秒（编辑一个音后要尽快能听到）。

### VocalCore（C）
- `ProjectPackage` 见文件注释。工程长度取人声和伴奏中较长的：伴奏短就补零，伴奏长（“分别导入”时伴奏带尾奏）就给人声结尾补静音，不截掉尾奏。
- 导入规则：不到 1 秒或几乎静音的录音会被拒绝（中文说明原因）；低于 32 kHz 的录音（电话录音等）先转成 44.1 kHz 再处理。
- `AudioFileIO` 用 AVAudioFile，读 m4a 时正确去掉编码器前置延迟（AVAudioFile 已处理）。写 M4A 时编码后把文件解码回来测真峰值，超过上限就按超出量再多降 0.05 dB 重新编码（最多 3 次），所以 M4A 的真峰值不超过编码前（或 `write(_:to:format:truePeakLimitDb:)` 给的上限）；WAV 原样写入。
- `Separation`：运行时查找和 Python 脚本见文件注释。参考之前成功跑过的脚本 `TestAudio/work/split.py`（本机文件，不在仓库里；用 `PYTHONPATH=demsep`，`env/bin/python`，模型 `models/hub/checkpoints/955717e8-8726e21a.th`，`apply_model(shifts=2, split=True, overlap=0.4)`，输入先按均值/标准差归一化）。进度：替换 demucs.apply 里的 tqdm 或自己分段调用，按行输出 `PROGRESS x`。Task 取消时终止子进程。
- `MixRenderer`：块大小 4096；补偿 `latencyFrames`；`normalize` 时做两遍：先测 makeup=0 的响度，算补偿增益，再渲染并测最终响度/真峰值。导出内容 `vocalWithEffects` = 伴奏静音，`backing` = 人声静音（都仍经过母带）。`tunedDryVocal` = 修音后干声原样（不经过效果，只做峰值保护到 -1 dBFS，不做响度标准化）。
  - 长度：带效果的导出（完整混音、人声带效果）结尾多渲染混响/延迟尾巴（按设置估算，最多 `MixRenderer.maxTailSeconds` = 3 秒，去掉 < -80 dBFS 的部分后余弦淡出到 0），原长度以内与不带尾巴时逐样本相同；干声和伴奏分轨与输入严格等长。测试用 `R3_TestHelpers.assertRenderLength` 检查。
  - 开头、结尾各 256 样本（`edgeFadeFrames`）淡入淡出，导出和试听共用同一个函数，录音首尾还有声音时不会“咔”一声。
- VocalBalance 在独立双轨导入时按当前预设选取至多 24 个包含歌声的 400 ms 窗口，分别测量人声效果链和伴奏让位后的响度，用两者差值的中位数确定伴奏输入增益，目标为人声领先 2.5 LU。母带补偿不参与这一步。工程重开、切换预设时保留输入增益。混音页可主动重算并撤销。
- 时间轴剪辑（`TimelineEdit.swift`）：非破坏。`Project.clips` 存保留的片段（原始录音里的秒，可以相邻 = 只拆分没删），nil = 整段（旧工程没有这个字段）。人声、伴奏、分析缓存、修音曲线、逐音修改都继续按原始录音的时间存，不随剪辑改动，所以永远对齐。`TimelineEdit.segments` 把片段换成样本段（相邻的合并），中间删掉东西的接缝以接缝为中心做 20 ms 等功率交叉淡化（多读接缝两侧原录音里的样本，成品长度 = 片段长度之和）；`flatten`/`apply` 拼出导出和测响度用的输入，`PlaybackRenderContext` 用同一套段落数据和同一个 `crossfadeGains` 实时播放，剪辑后试听与导出逐样本一致（`T_TimelinePlaybackTests`）。成品首尾淡入淡出仍由 `MixRenderer` 负责；修音干声不经过混音引擎，剪过时由调用方 `TimelineEdit.fadeEdges` 补上。
- 按录音匹配音色（`ToneMatch.swift`）：测这条录音相对校准录音的长期平均谱，把补偿（每个 1/3 倍频程最多 ±6 dB；一般按差值的 80% 补，4 kHz 以上需要往下收（录音偏亮）时按 60%）折算进人声 EQ 的增益，结果夹在 EQ 的 ±18 dB。EQ 全平（例如“原声自然”）时不做补偿。套预设、开关音色匹配、“存为我的预设”三处都走 `ToneMatch.adjustedEQ`，保证开关状态和 EQ 一致。
- 预设（`Presets.swift`）：至少 6 个内置预设，每个都写清楚 `summary`：
  1. `warm-intimate` 温润贴耳（默认）：依据 `docs/偏好参考-温润贴耳.md` 和 `docs/偏好参考-温润贴耳-参数.json`（都是本机资料），第二轮（R5）在用户自己的手机录音（Demucs 分离的人声）上按成品 `mellow-vox.wav` 重新校准，**具体数值以 `Presets.swift` 文件开头的校准说明为准**。要点：参照文档里的 EQ（1.6–3.9 kHz 收约 -3 dB 等）是针对原混音链路的；用户的手机录音本身偏暗，要做到同样的听感，EQ 实际是中高频和高频都提亮（1.75 kHz 约 +7.6 dB、9 kHz 钟形 +7 dB、6 kHz 高架 +10 dB），再用很强的齿音控制（4.3 kHz 起、阈值 -38 dBFS、最多 12 dB）压住齿音，处理后人声与 mellow-vox 在 140 Hz–15.4 kHz 各频段相差 ≤ 0.5 dB；低切 90 Hz；压缩很轻（阈值 -18、比例 1.5、补偿 +4 dB）；刺耳控制 1.5–4.6 kHz 最多约 1.8 dB；轻度颗粒饱和；混响预延迟 62 ms、衰减 1.15 s、高频衰减比约 0.55、湿声很轻（约 -23 dB）；伴奏随演唱让出 155–460 Hz 约 1.25 dB、1.05–4.45 kHz 约 1.95 dB；人声 − 伴奏约 6 LU；目标响度 -12 LUFS、真峰值 -1.5 dBTP；修音 center ≈ 0.55、drift ≈ 0.14、换气减弱 8 dB（第三轮 P1 从 4.5 改为 8，配合底噪压低更接近参照）。预设 EQ 各段增益不超过 ±12 dB（给音色匹配留余量）。
  2. `pop-smooth` 流行柔润：依据 `docs/偏好参考-流行柔润.md`——轻声提升最多约 1.9 dB；165–1850 Hz 轻度饱和；2.2–3.9 kHz 刺耳控制最多约 2.9 dB；近场房间预延迟 24 ms/衰减 0.46 s；主混响预延迟 61 ms/衰减 1.78 s/高频比约 0.52、混响避让；立体声延迟 217/326 ms、带避让；湿声合计比干声低约 16.7 dB；-12 LUFS。
  3. `clear-ballad` 清透抒情：更亮一点、空气感 +2 dB、混响稍长（约 2.2 s）、修音稍强。
  4. `close-clear` 贴耳清晰：干一些、近、咬字清楚（2–4 kHz 不收太多），混响很少。
  5. `natural` 原声自然：几乎不处理，只做低切、轻压缩、轻修音（center 0.3、drift 0），用来对比。
  6. `ktv-hall` KTV 大混响：明显的大厅混响 + 延迟，修音更强（center 0.8）。
  7. `hard-tune` 电音效果：style = .hard，hardRetuneMs ≈ 10。
- `vocalcli` 子命令（打印中文/英文都可以，便于脚本化验证）：
  - `vocalcli analyze <vocal.wav>`：输出时长、帧数、有声比例、音符数、调性、换气数、activeRMS、耗时。
  - `vocalcli tune <vocal.wav> <out.wav> [--center 0.55] [--drift 0.14] [--key auto|Ab:major] [--style natural|hard] [--breath 4] [--vibrato 1] [--a4 440] [--edit 音符编号:目标 …]`：修音并输出干声，打印修音前后音符中心与目标的平均偏差（音分）。`--edit` 可以写多次，目标是 MIDI 数字或音名（如 `--edit 12:63`、`--edit 12:Eb4`），等同于在应用里拖动音块改目标音，会逐个打印改过的音修音后实测的音高（编号见 `analyze --notes`）。
  - `vocalcli separate <mix> <outdir> [--fast]`：分离，打印进度。
  - `vocalcli render --vocal <v.wav> [--backing <b.wav>] [--preset id] [--content full|vocal|dry|backing] [--no-tune] <out.wav|out.m4a>`：完整流程（分析→修音→混音→导出），打印 LUFS/真峰值/耗时。
  - `vocalcli process <mix> <outdir> [--preset id]`：一条龙：分离 → 建工程包 → 分析 → 修音 → 渲染导出，最后打印工程包路径。
  - `vocalcli measure <file>`：综合响度、真峰值、采样峰值、时长。
  - `vocalcli presets`：列出预设。

### 应用（D/E/F）
- 状态：`AppState`（`@Observable`，主线程），用 `@Bindable var state: AppState` 绑定 `state.mixSettings.…` / `state.pitchSettings.…`；写入后 AppState 负责：更新 MixEngine、（修音相关）立即重算 `correctedCurve` 并在后台防抖（约 150 ms）重新渲染修音、记录撤销（0.6 s 内的连续修改合并为一步）、自动保存（防抖 2 s）、响度补偿重测（防抖 1 s，后台）。
- 主窗口布局：
  - 顶部工具栏：打开/新建、保存、预设菜单（内置 + 我的预设，可“存为我的预设”）、A/B（处理后/原声，等响度）、导出。
  - 无工程时：欢迎页，大面积拖放区“把唱歌录音拖到这里”，按钮：打开录音（带伴奏，自动分离）/ 只有人声 / 分别导入人声和伴奏 / 打开工程，最近工程列表；如果分离引擎不可用就说明并引导用“只有人声”。
  - 有工程时：上方细长的时间线概览（伴奏+人声波形、可视范围框、播放头、循环区，点击/拖动跳转）；中间大区域在“音高编辑”和“频响曲线”之间切换（分段控件；检查器切到“音色”页时自动切到频响曲线、切到“修音”页时切回音高编辑）；右侧固定宽度（约 340 pt）检查器；底部播放条（播放/暂停、回到开头、循环开关、时间、人声/伴奏静音按钮、表头）。
  - 进度面板：分离/分析/导出时显示标题、进度条、取消按钮。错误用 alert（标题“出了点问题”），中文说明；只是提示、不是出错的消息（例如录音里没找到音符、工程文件夹被删后已重新保存）用 `AppState.showNotice`，弹窗标题是“提示”。
- 快捷键：空格 播放/暂停；⌘O 打开；⌘S 保存；⌘E 导出；⌘Z/⇧⌘Z 撤销/重做；⌘A 选中全部音符；↑/↓ 选中音符升/降半音（⌥ 为 10 音分）；Delete 恢复选中音符为自动（剪辑轨上选着片段时删除片段）；⌘B 在播放头处拆分片段；B 切换 A/B；L 循环开关；Home 回到开头（第一个保留片段的开头）。
- 剪辑（`TimelineClipsView.swift`）：概览上方的剪辑条（拆分、删除、只留选中、恢复这段、恢复整段、成品时长）和概览下方的剪辑轨（与概览同一条横轴；片段 = 带迷你波形的圆角块，删掉的部分 = 斜线空隙；单击片段选中并移动播放头、拖两头改边界、双击空隙恢复、右键菜单）。删掉的部分在概览和音高编辑器里压暗。剪辑进撤销快照（一次拖边一步）、自动保存；播放、循环（两头落在空隙里时收到保留部分）、A/B、响度补偿、导出都只用保留的片段。
- 音高编辑器（E）：纵轴钢琴键（调内音的行用浅色底，C 标注八度），横轴时间（与概览同步的 `visibleStart/visibleDuration`）。画：原始音高曲线（灰）、修音后曲线（强调色）、音块（圆角矩形，位置 = 修正后中心，宽 = 音符时长；未修前的位置用淡色虚框；手动改过的音块颜色区分；bypass 的音块灰显）、播放头、循环区。交互：单击选中、⇧/⌘ 加选、空白处拖框多选、上下拖动音块改目标音（默认吸附半音，按住 ⌥ 自由到音分）、双击音块恢复自动、滚轮/触控板横向滚动、⌘+滚轮或捏合缩放时间、⌥+滚轮缩放纵向；点击时间标尺跳转播放位置。播放时自动翻页（followPlayhead）。只画可见部分，保证 60 fps。
  - 修音检查器（E）：修音开关、调性（自动识别结果 + 手动选择主音/大小调/半音阶 + “重新识别”）、风格（自然/电音）、音准居中、音高稳定、颤音保留、过渡平滑、保留起音、换气声减弱、A4 基准；选中音符时：显示音名、原始音高与目标（音分偏差）、目标微调（音分）、单独的居中/稳定、“不修这个音”、恢复自动。每个参数一句白话说明。
- 检查器其余页（F）：
  - 音色：低切（开关+频率）、EQ 频段列表（每段：开关、类型、频率、增益、Q，带中文用途名）、颗粒感（饱和）。
  - 动态：轻声提升、压缩（带增益衰减表）、齿音控制（带表）、刺耳控制（带表）。
  - 空间：近场房间、主混响、延迟（全部参数 + 避让）。
  - 混音：人声音量/声像/输入电平、伴奏音量/输入电平/让位三项/高架、母带（自动响度开关、目标响度选择：-14 流媒体 / -12 偏响 / -16 安静 / 自定义、真峰值上限、限幅开关）。
  - 频响曲线编辑器（中间大图）：20 Hz–20 kHz 对数横轴、±18 dB 纵轴、网格和刻度标签；背景实时频谱（`playback.vocalSpectrum`，平滑后画填充）；每个频段一个可拖动节点（横向=频率、纵向=增益，滚轮/捏合改 Q，双击节点关闭/开启，右键菜单改类型/删除重置），各频段单独的淡色曲线 + 总曲线（强调色）；低切也画进总曲线。节点悬停显示频率/增益/Q。
  - 表头：输出 L/R 峰值条（-60…0 dBFS，-1 dB 以上变红）、瞬时与短期 LUFS 数字、压缩/齿音/刺耳/限幅增益衰减小条。用 `TimelineView(.animation)` 或 30 Hz 计时器轮询 `state.playback.meters()`。
- 检查更新与一键更新（`Updater.swift`，核心逻辑在 `Sources/UpdateKit`，有单元测试）：启动时（距上次超过 20 小时）和窗口开着时每 6 小时读 GitHub Releases 上的 `update.json`；有新版本时弹“软件更新”窗口，顶栏和欢迎页显示“新版本”小胶囊；菜单“XYZ VocalStudio → 检查更新…”。更新包 `XYZ-VocalStudio.zip` 用 Ed25519 签名（私钥只在作者钥匙串里，公钥是 Info.plist 的 `VSUpdatePublicKey`，仓库是 `VSUpdateRepository`），验签、核对 Bundle ID 和版本、`codesign --verify` 都通过才在退出时替换应用，再用新版本重新打开当前工程。正在分离/导出时不自动退出（`Updater.quitBlocker`），等做完再装或退出时装。发布用 `scripts/release.sh`，本机实测用 `scripts/update-check.sh`。
- 视觉：系统深色/浅色都要好看；强调色 `Color.vocalAccent`；控件统一用 `Components.swift`。以剪辑条/剪辑轨为参照的统一规范在 `Components.swift` 的 `VocalStyle`：圆角（胶囊里的小块 6、工具条按钮 7、分段外框 8、卡片 10）、两层工具条底色（顶栏和播放条 `chrome`、剪辑条和中间区切换条 `strip`）、卡片底色/边线、凹槽 `well`、强调色渐变；按钮用 `.soft`（普通）和 `.accent`（主按钮），分段切换用 `AccentSegmentedControl`，开关用 `.accentSwitch` / `.accentSwitchOnly`，对话框标题用 `SheetHeader`。这些自绘控件在窗口不在前台时也保持强调色。
