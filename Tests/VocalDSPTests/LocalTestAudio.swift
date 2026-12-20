import Foundation

/// 本机测试素材和临时输出的位置。
///
/// 真实录音素材不在仓库里：默认放在仓库根目录的 `TestAudio/`（已写进 .gitignore），
/// 里面是 `work/`、`outputs/`、`fixtures/` 三个文件夹（或指向它们的链接）；
/// 也可以用环境变量 `VOCALSTUDIO_TEST_AUDIO` 指定别的文件夹。找不到素材时，用到它的测试会跳过。
enum LocalTestAudio {
    /// 仓库根目录（这个文件在 Tests/<测试目标>/ 下）
    static let repoRoot: String = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path

    static let root: String = {
        if let env = ProcessInfo.processInfo.environment["VOCALSTUDIO_TEST_AUDIO"], !env.isEmpty {
            return (env as NSString).expandingTildeInPath
        }
        return repoRoot + "/TestAudio"
    }()

    /// 末尾都带 “/”
    static let workDir = root + "/work/"
    static let outputsDir = root + "/outputs/"
    static let fixturesDir = root + "/fixtures/"

    /// 测试写出的试听文件放在系统临时目录下
    static let scratchDir = NSTemporaryDirectory() + "XYZVocalStudioTests/"
}
