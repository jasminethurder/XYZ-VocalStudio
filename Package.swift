// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "VocalStudio",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "VocalStudio", targets: ["VocalStudio"]),
        .executable(name: "vocalcli", targets: ["vocalcli"]),
        .library(name: "VocalCore", targets: ["VocalCore"]),
    ],
    targets: [
        // 实时/离线通用的效果器：EQ、动态、饱和、混响、延迟、伴奏避让、限幅、响度测量、重采样、频谱
        .target(name: "VocalDSP", swiftSettings: [.unsafeFlags(["-Ounchecked"], .when(configuration: .release))]),
        // 音高分析与修音：YIN 音高检测、音符切分、调性识别、换气检测、修音曲线、PSOLA 重合成
        .target(name: "VocalPitch", swiftSettings: [.unsafeFlags(["-Ounchecked"], .when(configuration: .release))]),
        // 工程文件、音频读写、预设、人声分离（调用本地 Demucs）、离线混音渲染
        .target(name: "VocalCore", dependencies: ["VocalDSP", "VocalPitch"]),
        // 检查更新和一键更新的核心逻辑：版本比较、update.json、Ed25519 签名、验证并替换应用（不依赖界面，便于测试）
        .target(name: "UpdateKit"),
        // SwiftUI 应用
        .executableTarget(name: "VocalStudio", dependencies: ["VocalCore", "VocalDSP", "VocalPitch", "UpdateKit"]),
        // 命令行工具：批处理、测试和验证
        .executableTarget(name: "vocalcli", dependencies: ["VocalCore", "VocalDSP", "VocalPitch"]),
        // 发布新版本用：生成签名密钥、给更新包签名、生成 update.json（见 scripts/release.sh）
        .executableTarget(name: "VocalStudioRelease", dependencies: ["UpdateKit"]),
        .testTarget(name: "VocalDSPTests", dependencies: ["VocalDSP"]),
        .testTarget(name: "VocalPitchTests", dependencies: ["VocalPitch", "VocalDSP"]),
        .testTarget(name: "VocalCoreTests", dependencies: ["VocalCore"]),
        // 应用层（AppState、界面几何等纯逻辑）的测试
        .testTarget(name: "VocalStudioTests", dependencies: ["VocalStudio"]),
        .testTarget(name: "UpdateKitTests", dependencies: ["UpdateKit"]),
    ]
)
