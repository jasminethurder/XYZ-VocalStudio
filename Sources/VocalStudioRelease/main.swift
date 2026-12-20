import Foundation
import UpdateKit

// 发布新版本用的小工具（由 scripts/release.sh 调用）。私钥只从标准输入读取，不出现在命令行参数里。
//   VocalStudioRelease keygen                      生成新私钥（base64，输出到标准输出）
//   VocalStudioRelease public-key   < 私钥          由私钥算出公钥
//   VocalStudioRelease sign <文件>  < 私钥          对文件签名
//   VocalStudioRelease verify <文件> <签名> <公钥>   验证签名，通过时退出码为 0
//   VocalStudioRelease manifest --version V --build B --min-os M --url U --signature S <zip>  < 更新说明
//                                              生成 update.json

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func stdinText() -> String {
    String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
}

func readFile(_ path: String) -> Data {
    guard let d = FileManager.default.contents(atPath: path) else { fail("读不到文件：\(path)") }
    return d
}

var args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { fail("用法：VocalStudioRelease keygen | public-key | sign | verify | manifest") }
args.removeFirst()

switch command {
case "keygen":
    print(UpdateSignature.generatePrivateKey())

case "public-key":
    do { print(try UpdateSignature.publicKey(fromPrivateKey: stdinText())) } catch { fail("私钥格式不对") }

case "sign":
    guard args.count == 1 else { fail("用法：VocalStudioRelease sign <文件> < 私钥") }
    do { print(try UpdateSignature.sign(readFile(args[0]), privateKey: stdinText())) } catch { fail("私钥格式不对") }

case "verify":
    guard args.count == 3 else { fail("用法：VocalStudioRelease verify <文件> <签名> <公钥>") }
    if UpdateSignature.isValid(args[1], for: readFile(args[0]), publicKey: args[2]) {
        print("签名正确")
    } else {
        fail("签名不对")
    }

case "manifest":
    var options: [String: String] = [:]
    var zip: String?
    var i = 0
    while i < args.count {
        let a = args[i]
        if a.hasPrefix("--"), i + 1 < args.count {
            options[String(a.dropFirst(2))] = args[i + 1]
            i += 2
        } else {
            zip = a
            i += 1
        }
    }
    guard let zip, let version = options["version"], let urlString = options["url"],
          let url = URL(string: urlString), let signature = options["signature"] else {
        fail("用法：VocalStudioRelease manifest --version V --build B --min-os M --url U --signature S <zip> < 更新说明")
    }
    let notes = stdinText().trimmingCharacters(in: .whitespacesAndNewlines)
    let manifest = UpdateManifest(version: version, build: options["build"], minimumSystemVersion: options["min-os"],
                                  url: url, size: readFile(zip).count, signature: signature,
                                  notes: notes.isEmpty ? nil : notes)
    do {
        FileHandle.standardOutput.write(try manifest.encoded())
        print()
    } catch {
        fail("生成 update.json 失败：\(error)")
    }

default:
    fail("不认识的命令：\(command)")
}
