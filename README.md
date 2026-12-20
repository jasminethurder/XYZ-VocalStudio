# XYZ VocalStudio

给自己唱歌用的修音、调音、混音软件。把一段唱歌录音拖进来，它会自动把人声和伴奏分开，识别调性、修正音准、调好音色和混响，再按你喜欢的风格混回伴奏里导出。所有处理都在本机完成，不联网，不依赖收费插件。

用 SwiftUI 原生编写，音频处理（EQ、压缩、齿音控制、混响、延迟、限幅、响度测量、音高检测和修音）全部是自己写的 Swift 代码；只有人声/伴奏分离用了开源的 Demucs 模型（本机 Python 运行，用 Apple GPU 加速）。

## 能做什么

- **一键处理**：拖入录音后自动分离人声和伴奏、测量音量、识别调性和每个音符，并套用默认的“温润贴耳”效果，马上就能试听。
- **修音**：和 Melodyne 的思路类似，把每个音往准的位置拉（“音准居中”），拉平音里的慢速跑调（“音高稳定”），颤音、起音滑音和尾音都保留。也可以在音高编辑器里直接拖动音块改到别的音，双击恢复自动。还有“电音效果”模式。修音会保持原来的音色（共振峰），不会变成“花栗鼠”声。
- **音色（频响曲线）**：可拖动节点的 EQ 曲线编辑器，背景显示实时频谱；低切、颗粒感（饱和）。
- **按录音匹配音色**：内置预设是按一版参考成品（“温润贴耳版”）校准的。导入新录音时，软件会测量这条录音的整体音色，自动补偿麦克风和环境的差别，让效果更接近同一种听感。可以在“音色”页关掉。
- **动态**：底噪压低（不唱的时候把分离残留和底噪压下去）、轻声提升、压缩、齿音控制、刺耳控制，每个都有实时的压缩量表。
- **空间**：近场房间、主混响、立体声延迟，唱歌时混响自动让开，停顿时再散开。
- **混音和母带**：人声/伴奏音量和声像，伴奏在唱歌时自动让出人声的频段；自动响度（默认 -12 LUFS）和真峰值限幅，导出就是可以直接发出去的音量。
- **A/B 对比**：一键在处理后和原声之间切换，两边音量自动对齐，比较时不会被“更响”骗到。
- **撤销/重做、自动保存**：所有修改都能撤销，一次拖动算一步；工程每次修改后自动保存。
- **导出**：完整混音、只要人声（带效果）、修音后的干声、只要伴奏；WAV（24 位、16 位、32 位浮点）或 M4A。

## 内置预设

| 预设 | 听感 |
| --- | --- |
| 温润贴耳（默认） | 温柔、像在耳边轻唱：声音有厚度又清楚，齿音和换气声收得柔和，混响很轻，伴奏稍退。适合抒情慢歌 |
| 流行柔润 | 和温润贴耳一样温柔清楚，轻声更饱满；唱字时混响让开，句尾带着混响和回声自然散开。适合流行情歌 |
| 清透抒情 | 更亮、更通透，高处多一点空气感；混响长一些，音准修得稍多。适合安静、长音多的慢歌 |
| 贴耳清晰 | 干、近，咬字最清楚，几乎听不出混响，人声更靠前。适合字多、节奏快的歌 |
| 细腻颗粒 | 中低频更厚、带一点颗粒感，高处柔一些，暖、有点复古。适合民谣和老歌 |
| 原声自然 | 几乎不加工，保留录音本来的音色，用来和其他效果对比 |
| KTV 大混响 | 混响和回声很明显，音准修得更多。适合热闹、想要气氛的歌 |
| 电音效果 | 音高贴在音阶上，转音有明显的“电音”跳变。适合做效果，不适合抒情歌 |

调好的设置可以“存为我的预设”，以后在预设菜单里直接选。

## 安装

需要 macOS 14 或更高版本、Apple 芯片的 Mac。

### 从源码构建

需要 Command Line Tools（`xcode-select --install`），不需要 Xcode。

```bash
./scripts/build-app.sh
```

生成的应用在 `build/XYZ VocalStudio.app`。用下面的命令构建并安装到“应用程序”文件夹（旧版会先移到废纸篓）：

```bash
./scripts/build-app.sh install
```

### 人声/伴奏分离引擎

分离用的 Python 运行环境和 Demucs 模型不放在仓库里，软件到下面这个位置找它：

```
~/Library/Application Support/XYZ VocalStudio/Separator/
├── runtime.json          # pythonPath、pythonPaths、modelPath
├── python/               # 独立的 Python 3.12
├── site-packages/        # torch、numpy、scipy、soundfile
├── demucs-lib/           # demucs 源码
└── models/htdemucs-955717e8.th
```

这个运行环境不随软件分发，换一台 Mac 要自己准备一次：

1. 建一个装好 Demucs 的 Python 环境：

   ```bash
   python3 -m venv ~/demucs-env
   ~/demucs-env/bin/pip install demucs soundfile
   ```

2. 下载 htdemucs 模型。它会存到 `~/.cache/torch/hub/checkpoints/955717e8-8726e21a.th`：

   ```bash
   ~/demucs-env/bin/python -c "from demucs.pretrained import get_model; get_model('htdemucs')"
   ```

3. 新建 `~/Library/Application Support/XYZ VocalStudio/Separator/runtime.json`。路径都要写完整，不能用 `~`：

   ```json
   {
     "pythonPath": "/Users/你的用户名/demucs-env/bin/python",
     "pythonPaths": [],
     "modelPath": "/Users/你的用户名/.cache/torch/hub/checkpoints/955717e8-8726e21a.th"
   }
   ```

   `pythonPaths` 是额外加进 `PYTHONPATH` 的文件夹。像上面这样用 venv 时留空就行；如果像本节开头的目录结构那样把 site-packages 和 demucs 源码分开放，就把这两个文件夹写进去。

Apple 芯片的 Mac 会自动用 GPU 分离。没有分离引擎时，软件仍然能用：选“只有人声”导入干声，或者“分别导入人声和伴奏”。

## 使用

1. 打开软件，把唱歌录音拖到窗口里（m4a、mp3、wav、aiff 都可以）。如果录音里有伴奏，选“带伴奏，自动分离”，大约 15–20 秒处理完；如果只有人声，选“只有人声”。
2. 按空格试听。不满意就在顶部的预设菜单换一个风格，或者按 B 和原声对比。
3. 想细调：
   - **修音**页和中间的音高编辑器：调“音准居中”“音高稳定”的强度；某个音修得不对，直接上下拖动它，或双击恢复自动。
   - **音色**页和中间的频响曲线：拖动节点改频段。
   - **动态 / 空间 / 混音**页：齿音、混响大小、人声和伴奏的比例。
4. 按 ⌘E 导出。工程会自动保存在 `~/Music/XYZ VocalStudio/`，下次从欢迎页的“最近的工程”打开就能接着改。

### 快捷键

| 按键 | 作用 |
| --- | --- |
| 空格 | 播放 / 暂停 |
| B | 切换处理后 / 原声 |
| L | 循环开关 |
| Home | 回到开头 |
| ⌘O / ⌘S / ⌘E | 打开 / 保存 / 导出 |
| ⌘Z / ⇧⌘Z | 撤销 / 重做 |
| ⌘A | 选中全部音符 |
| ↑ / ↓ | 选中的音符升 / 降半音（按住 ⌥ 为 10 音分） |
| Delete | 选中的音符恢复自动 |

音高编辑器里：⌘+滚轮或双指捏合缩放时间，⌥+滚轮缩放音高，按住 ⌥ 拖动音块可以不吸附到半音。

## 命令行工具

应用包里带了一个 `vocalcli`，可以不开界面批量处理，也方便检查效果：

```bash
VC="/Applications/XYZ VocalStudio.app/Contents/MacOS/vocalcli"
"$VC" process 唱歌录音.m4a 输出目录 --preset warm-intimate   # 分离 → 修音 → 混音 → 导出
"$VC" presets                                               # 列出预设
"$VC" measure 成品.wav                                       # 响度、真峰值
"$VC" analyze 人声.wav                                       # 调性、音符数、换气数
```

完整的子命令见 `"$VC" help`。

## 开发

```bash
swift build
swift test
```

- `Sources/VocalDSP`：实时混音引擎和全部效果器（试听和导出用同一套代码）
- `Sources/VocalPitch`：音高检测、音符切分、调性识别、修音曲线、PSOLA 移调
- `Sources/VocalCore`：工程文件、音频读写、分离、预设、音色匹配、离线渲染
- `Sources/VocalStudio`：界面
- `Sources/vocalcli`：命令行工具

模块划分和各部分的质量要求见 [ARCHITECTURE.md](ARCHITECTURE.md)。

部分测试要用真实的唱歌录音，这些素材不在仓库里：默认从仓库根目录的 `TestAudio/` 读（里面放 `work/`、`outputs/`、`fixtures/`），也可以用环境变量 `VOCALSTUDIO_TEST_AUDIO` 指定别的文件夹。没有素材时，这些测试会自动跳过。
