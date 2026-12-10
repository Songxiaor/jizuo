#!/usr/bin/env python3
"""把 LinkDigest 打成可分发的 DMG。

和 `build-and-deploy-local.py` 的分别:那个是把产物换到本机日常使用的位置,
这个是产出一个能上传、能给别人下载的磁盘映像。两者共用同一套 bundle 组装
逻辑(`release_unit`),所以别人下载到的东西和你本机跑的是同一个装配。

显式传入 `--ad-hoc` 时只做本机测试签名(`codesign -s -`)。正式分发必须
同时传入 Developer ID Application 身份和 Keychain 公证凭据名称；脚本会启用
hardened runtime,完成 App/DMG 公证、stapling 与 Gatekeeper 验证。两种模式不能
混用,任何一步失败都不会被当成正式分发成功。
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import importlib.util
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
NATIVE_HOST_SCRIPTS = ROOT / "scripts/native-host"
sys.path.insert(0, str(NATIVE_HOST_SCRIPTS))


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {name} from {path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


stable_host = load_module("stable_host", NATIVE_HOST_SCRIPTS / "stable_host.py")
release_unit = load_module("linkdigest_release_unit", NATIVE_HOST_SCRIPTS / "release_unit.py")

DMG_BACKGROUND = ROOT / "apps/desktop/Assets/DMGBackground.png"
DMG_BACKGROUND_RETINA = ROOT / "apps/desktop/Assets/DMGBackground@2x.png"
SPARKLE_TOOLS = ROOT / "apps/desktop/.build/artifacts/sparkle/Sparkle/bin"
SPARKLE_NAMESPACE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
# Finder 的标题栏约 40pt；外框 760×540 对应 760×500 的背景内容区，
# 不会出现普通文件夹式的滚动条或把底部辅助文件裁掉。
DMG_WINDOW_BOUNDS = (180, 120, 940, 660)
DMG_ICON_SIZE = 96


def run(
    *command: str,
    cwd: Path | None = None,
    env: dict[str, str] | None = None,
) -> None:
    subprocess.run(command, check=True, cwd=cwd, env=env)


def distribution_signing(
    signing_identity: str | None,
    notary_keychain_profile: str | None,
) -> tuple[str | None, str | None]:
    if (signing_identity is None) != (notary_keychain_profile is None):
        raise RuntimeError("正式分发必须同时提供 --signing-identity 和 --notary-keychain-profile")
    if signing_identity is not None and not signing_identity.startswith("Developer ID Application: "):
        raise RuntimeError("--signing-identity 必须是 Developer ID Application 身份")
    if notary_keychain_profile is not None and not notary_keychain_profile.strip():
        raise RuntimeError("--notary-keychain-profile 不能为空")
    return signing_identity, notary_keychain_profile


def release_signing_mode(
    ad_hoc: bool,
    signing_identity: str | None,
    notary_keychain_profile: str | None,
) -> tuple[str | None, str | None]:
    signing_identity, notary_keychain_profile = distribution_signing(
        signing_identity, notary_keychain_profile
    )
    if ad_hoc and signing_identity is not None:
        raise RuntimeError("--ad-hoc 不能与正式分发参数同时使用")
    if not ad_hoc and signing_identity is None:
        raise RuntimeError("请选择 --ad-hoc 测试包，或同时提供正式签名与公证参数")
    return signing_identity, notary_keychain_profile


def swift_build_environment() -> dict[str, str]:
    """Use the caller's Xcode, or the validated full Xcode used by release builds."""
    environment = os.environ.copy()
    if not environment.get("DEVELOPER_DIR"):
        environment["DEVELOPER_DIR"] = release_unit.validate_full_xcode_developer_dir(
            release_unit.XCODE_DEVELOPER_DIR
        )
    return environment


def apple_script_string(value: str) -> str:
    """把受控文件名安全地放进 AppleScript 字符串。"""
    return value.replace("\\", "\\\\").replace('"', '\\"')


def configure_finder_layout(
    mountpoint: Path, volume_name: str, app_name: str, extension_name: str
) -> None:
    """写入 Finder 的固定窗口、背景和图标位置（最终保存在 `.DS_Store`）。"""
    background = mountpoint / ".background" / DMG_BACKGROUND.name
    retina_background = mountpoint / ".background" / DMG_BACKGROUND_RETINA.name
    for candidate in (background, retina_background):
        if not candidate.is_file():
            raise RuntimeError(f"DMG 背景不存在：{candidate}")

    # `.background` 只服务 Finder，不应该作为第五个安装项显示给用户。
    run("/usr/bin/xcrun", "SetFile", "-a", "V", str(background.parent))

    left, top, right, bottom = DMG_WINDOW_BOUNDS
    script = f'''
tell application "Finder"
  tell disk "{apple_script_string(volume_name)}"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set pathbar visible of container window to false
    set bounds of container window to {{{left}, {top}, {right}, {bottom}}}
    set viewOptions to icon view options of container window
    set arrangement of viewOptions to not arranged
    set icon size of viewOptions to {DMG_ICON_SIZE}
    set text size of viewOptions to 13
    set label position of viewOptions to bottom
    set shows item info of viewOptions to false
    set shows icon preview of viewOptions to false
    set background picture of viewOptions to file ".background:{DMG_BACKGROUND.name}"
    set position of item "{apple_script_string(app_name)}" to {{180, 245}}
    set position of item "Applications" to {{580, 245}}
    set position of item "安装说明.txt" to {{160, 390}}
    set position of item "{apple_script_string(extension_name)}" to {{570, 390}}
    update without registering applications
    delay 2
    close
  end tell
end tell
'''
    run("/usr/bin/osascript", "-e", script)

    # Finder 关闭窗口后才落盘 `.DS_Store`；不要靠固定长等待掩盖写入失败。
    ds_store = mountpoint / ".DS_Store"
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline and not ds_store.is_file():
        time.sleep(0.1)
    if not ds_store.is_file() or ds_store.stat().st_size == 0:
        raise RuntimeError("Finder 没有写入 DMG 布局元数据 `.DS_Store`")


def remove_forbidden_signing_metadata(app: Path) -> None:
    """移除 Finder 在可写 DMG 上附加的两类 codesign 禁止元数据。

    Finder 读取 versioned framework 时可能给 `Sparkle.framework` 写入
    `com.apple.FinderInfo`。它不改变文件 bytes，却会让用户把 App 拖出 DMG
    后执行 `codesign --strict` 失败。只清理这两种 Apple 明确禁止附着在已签名
    bundle 上的 xattr；不碰 quarantine、provenance 或用户文件。
    """
    forbidden = ("com.apple.FinderInfo", "com.apple.ResourceFork")
    bundle_roots = {app}
    for root, directories, files in os.walk(app, followlinks=False):
        del files
        directory = Path(root)
        for name in directories:
            candidate = directory / name
            if not candidate.is_symlink() and candidate.suffix in {".app", ".bundle", ".framework", ".xpc"}:
                bundle_roots.add(candidate)
    for bundle in sorted(bundle_roots, key=lambda path: os.fsencode(str(path))):
        listing = subprocess.run(
            ["/usr/bin/xattr", "-l", str(bundle)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            check=False,
        )
        if listing.returncode != 0:
            raise RuntimeError(
                f"无法检查签名 App 的 Finder 元数据：{bundle}: "
                f"{listing.stderr.decode(errors='replace').strip()}"
            )
        for attribute in forbidden:
            if attribute.encode("utf-8") + b":" in listing.stdout:
                run("/usr/bin/xattr", "-d", attribute, str(bundle))
    inventory = subprocess.run(
        ["/usr/bin/xattr", "-l", "-r", str(app)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
    if inventory.returncode != 0:
        raise RuntimeError(
            "无法复核签名 App 的扩展属性："
            + inventory.stderr.decode(errors="replace").strip()
        )
    if any(attribute.encode("utf-8") in inventory.stdout for attribute in forbidden):
        raise RuntimeError("签名 App 仍含 codesign 禁止的 Finder 元数据")


def remove_forbidden_signing_metadata_and_verify(app: Path) -> None:
    remove_forbidden_signing_metadata(app)
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", str(app))


def attach_read_write_image(image: Path) -> tuple[str, Path]:
    """挂载读写映像并返回其精确 leaf device 与 `/Volumes` 挂载点。"""
    result = subprocess.run(
        [
            "/usr/bin/hdiutil", "attach", str(image),
            "-readwrite", "-noverify", "-nobrowse", "-plist",
        ],
        check=True,
        capture_output=True,
    )
    payload = plistlib.loads(result.stdout)
    mounted = [
        entity for entity in payload.get("system-entities", [])
        if entity.get("mount-point") and entity.get("dev-entry")
    ]
    if len(mounted) != 1:
        raise RuntimeError(f"DMG 挂载结果不唯一：{mounted!r}")
    return str(mounted[0]["dev-entry"]), Path(mounted[0]["mount-point"])


def build_universal(work: Path) -> Path:
    """构建 universal 二进制,返回产物目录。

    Intel 机器上跑 arm64-only 的包会直接打不开,而下载的人里一定有 Intel Mac。
    """
    flags = ["swift", "build", "-c", "release"]
    for architecture in stable_host.SUPPORTED_ARCHITECTURES:
        flags += ["--arch", architecture]
    package = ROOT / "apps/desktop"
    environment = swift_build_environment()
    run(*flags, cwd=package, env=environment)
    shown = subprocess.run(
        [*flags[:2], "--show-bin-path", *flags[2:]],
        check=True, cwd=package, capture_output=True, text=True, env=environment,
    )
    return Path(shown.stdout.strip()).resolve()


def sign_release(
    app: Path,
    bundle_identifier: str,
    signing_identity: str | None = None,
) -> None:
    if signing_identity is None:
        run("/usr/bin/codesign", "--force", "--deep", "--sign", "-",
            "--identifier", bundle_identifier, str(app))
    else:
        run(
            "/usr/bin/codesign", "--force", "--deep", "--options", "runtime",
            "--timestamp", "--sign", signing_identity, "--identifier", bundle_identifier,
            str(app),
        )
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", str(app))


# 发布包只带剥离后的二进制。SwiftPM release 产物里留着完整调试符号表，
# 主程序一半体积是它（0.3.13 arm64 切片 76MB，剥离后 37MB）。
# `-S -x` 只去调试符号和本地符号，保留全局符号；崩溃调用栈靠同次构建导出的
# dSYM 还原（LC_UUID 不变）。剥离会让已有签名失效，所以必须发生在签名之前。
def strip_symbols(binary: Path) -> None:
    run("/usr/bin/strip", "-S", "-x", str(binary))


def export_dsyms(binary_root: Path, names: tuple[str, ...], destination: Path) -> None:
    """从未剥离的构建产物导出 dSYM；放在输出目录的子目录里，不进校验和、不上传。"""
    if destination.exists():
        shutil.rmtree(destination)
    destination.mkdir(parents=True)
    for name in names:
        run("/usr/bin/dsymutil", str(binary_root / name), "-o", str(destination / f"{name}.dSYM"))


def sign_native_host(
    source: Path,
    destination: Path,
    host_name: str,
    signing_identity: str | None = None,
) -> Path:
    """剥离并签名临时副本，让 Host 包的校验和绑定签名后的 universal 二进制。"""
    destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    shutil.copy2(source, destination, follow_symlinks=False)
    os.chmod(destination, 0o755)
    strip_symbols(destination)
    if signing_identity is None:
        run(
            "/usr/bin/codesign", "--force", "--sign", "-",
            "--identifier", host_name, str(destination),
        )
    else:
        run(
            "/usr/bin/codesign", "--force", "--options", "runtime", "--timestamp",
            "--sign", signing_identity, "--identifier", host_name, str(destination),
        )
    run("/usr/bin/codesign", "--verify", "--strict", str(destination))
    return destination


def native_host_package(app: Path, config: dict) -> Path:
    return app / "Contents/Resources/NativeHost" / (
        f"LinkDigestNativeHost-{config['productVersion']}-macos-arm64"
    )


def verify_app_native_host(app: Path, config: dict) -> None:
    stable_host.verify_package(native_host_package(app, config), ROOT)


def sign_and_verify_app(
    app: Path,
    bundle_identifier: str,
    config: dict,
    signing_identity: str | None = None,
) -> None:
    sign_release(app, bundle_identifier, signing_identity)
    # `codesign --deep` 不会签 Resources/NativeHost；但它仍可能改变 bundle
    # 内容。最终封装后重验 Host seal，不能把先前检查当作最终事实。
    verify_app_native_host(app, config)


def notarize_and_staple_app(app: Path, work: Path, keychain_profile: str) -> None:
    work.mkdir(parents=True, exist_ok=False)
    submission = work / "app-for-notarization.zip"
    run(
        "/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent",
        str(app), str(submission),
    )
    run(
        "/usr/bin/xcrun", "notarytool", "submit", str(submission),
        "--keychain-profile", keychain_profile, "--wait",
    )
    run("/usr/bin/xcrun", "stapler", "staple", str(app))
    run("/usr/bin/xcrun", "stapler", "validate", str(app))
    run("/usr/sbin/spctl", "--assess", "--type", "execute", "--verbose=2", str(app))


def sign_notarize_and_staple_dmg(
    dmg: Path,
    signing_identity: str,
    keychain_profile: str,
) -> None:
    run(
        "/usr/bin/codesign", "--force", "--timestamp", "--sign",
        signing_identity, str(dmg),
    )
    run("/usr/bin/codesign", "--verify", "--strict", str(dmg))
    run(
        "/usr/bin/xcrun", "notarytool", "submit", str(dmg),
        "--keychain-profile", keychain_profile, "--wait",
    )
    run("/usr/bin/xcrun", "stapler", "staple", str(dmg))
    run("/usr/bin/xcrun", "stapler", "validate", str(dmg))
    run(
        "/usr/sbin/spctl", "--assess", "--type", "open",
        "--context", "context:primary-signature", "--verbose=2", str(dmg),
    )


def create_host_package(
    binary_root: Path,
    work: Path,
    config: dict,
    signing_identity: str | None = None,
) -> Path:
    """签名 Host 副本并将其封装成严格校验的 universal Host package。"""
    signed_host = sign_native_host(
        binary_root / config["entrypoint"],
        work / "signed-native-host" / config["entrypoint"],
        config["hostName"],
        signing_identity,
    )
    host_package = work / "host-package" / (
        f"LinkDigestNativeHost-{config['productVersion']}-macos-arm64"
    )
    host_package.parent.mkdir(mode=0o700)
    stable_host.create_package(
        signed_host,
        binary_root / config["resourceBundle"],
        host_package,
        ROOT,
    )
    stable_host.verify_package(host_package, ROOT)
    return host_package


# 说明里出现的名字必须是**用户在 Finder 和系统弹窗里真正看到的那个**。
# App 的 CFBundleDisplayName 是「汲作」,而这份说明原本通篇写 LinkDigest——
# 于是它让用户去找「已阻止使用 LinkDigest」那一行,而系统显示的是「汲作」。
# 在一个用户已经被拦下、正在犯嘀咕的时刻,让他找一个不存在的字符串,
# 是这份说明唯一不能犯的错。名字取自 config/app-release.json,不再手写。
AD_HOC_INSTALL_NOTE_TEMPLATE = """{name} 安装说明
====================

1. 把 {name} 拖进「应用程序」文件夹。

2. 第一次打开会被系统拦下。

   这个 App 没有购买苹果的开发者签名（99 美元/年），
   所以 macOS 会提示「无法验证开发者」，
   在某些系统版本上甚至会说「已损坏，应移到废纸篓」。

   这表示系统无法验证开发者身份，不能单独证明文件是否安全。
   请只使用 GitHub 官方发布页下载的安装包，并核对版本与文件摘要。

3. 怎么打开：

   · 双击 {name}，看到拦截提示后点「完成」或「好」
   · 打开「系统设置」→「隐私与安全性」
   · 往下滚到最底部，会看到一行
     "已阻止使用 {name}，因为来自身份不明的开发者"
   · 点它右边的「仍要打开」
   · 再确认一次，输入你的开机密码

   之后每次打开就都正常了，不用再重复。

   （macOS 15 起苹果取消了「右键→打开」这条捷径，
     只能走上面这个系统设置的路径。）

4. 浏览器扩展（可选，但推荐）

   如果你想一键保存正在看的网页/视频，需要装配套扩展：

   · 回到 {name}，打开「设置 → 浏览器支持」
   · 点「打开扩展文件夹」；{name} 会把内置扩展复制到固定位置并在 Finder 里选中
   · 打开 Chrome，地址栏输入 chrome://extensions
   · 打开右上角「开发者模式」
   · 点「加载已解压的扩展程序」，选择 Finder 刚刚选中的「{name}浏览器扩展」
   · 回到 {name}，在同一页面完成连接

5. 需要配置模型才能用总结/翻译

   打开「设置 → 模型服务」，填入任一 OpenAI 兼容服务的
   Base URL、模型名和 API Key（DeepSeek、Kimi 等都可以）。

   视频转文字和图片文字识别在本机处理，不需要联网。
"""

DISTRIBUTION_INSTALL_NOTE_TEMPLATE = """{name} 安装说明
====================

1. 把 {name} 拖进「应用程序」文件夹。

2. 从「应用程序」打开 {name}。本安装包应已完成 Developer ID 签名和苹果公证，
   不需要关闭 Gatekeeper、清除 quarantine 或执行 sudo 命令。

3. 浏览器扩展是可选功能。需要保存登录后才能看到的页面时，再打开
   「设置 → 浏览器支持」，按页面指引安装。

4. 使用总结、翻译、脑图等 AI 功能前，在「设置 → 模型服务」中配置
   你自己的 OpenAI-compatible 服务。

如果系统仍提示无法验证开发者，请停止安装并在 GitHub Issues 反馈；
不要绕过系统安全设置继续打开。
"""


def install_note(display_name: str, developer_id_signed: bool) -> str:
    template = (
        DISTRIBUTION_INSTALL_NOTE_TEMPLATE
        if developer_id_signed
        else AD_HOC_INSTALL_NOTE_TEMPLATE
    )
    return template.format(name=display_name)


def build_dmg(
    app: Path,
    extension: Path,
    output: Path,
    version: str,
    display_name: str,
    edition: str,
    developer_id_signed: bool = False,
    configure_layout: bool = True,
) -> None:
    """组装带固定 Finder 安装界面的压缩 DMG。"""
    with tempfile.TemporaryDirectory(prefix="linkdigest-dmg-stage.", dir="/private/tmp") as tmp:
        work = Path(tmp)
        stage = work / "LinkDigest"
        stage.mkdir()
        shutil.copytree(app, stage / app.name, symlinks=True)
        shutil.copytree(extension, stage / extension.name, symlinks=False)
        # 「应用程序」的软链:让拖拽安装成为一个不用解释的动作。
        (stage / "Applications").symlink_to("/Applications")
        (stage / "安装说明.txt").write_text(
            install_note(display_name, developer_id_signed), encoding="utf-8"
        )
        background_directory = stage / ".background"
        background_directory.mkdir()
        shutil.copy2(DMG_BACKGROUND, background_directory / DMG_BACKGROUND.name)
        # Finder 以基础文件名记录背景；同目录的 `@2x` 版本供 Retina 屏自动取用。
        shutil.copy2(
            DMG_BACKGROUND_RETINA,
            background_directory / DMG_BACKGROUND_RETINA.name,
        )

        if output.exists():
            output.unlink()
        read_write_image = work / "layout.dmg"
        # 用唯一的临时卷名配置 Finder，避免用户恰好仍挂载着上一个正式 DMG 时，
        # AppleScript 把布局写进旧的只读卷。布局写完后再改成正式展示名。
        layout_volume_name = f"JizuoLayout-{os.getpid()}-{edition[:1]}"
        final_volume_name = f"{display_name} {version} {edition}"
        run(
            "/usr/bin/hdiutil", "create",
            "-volname", layout_volume_name,
            "-srcfolder", str(stage),
            "-fs", "HFS+",
            "-ov", "-format", "UDRW",
            str(read_write_image),
        )

        mounted_device: str | None = None
        try:
            mounted_device, mountpoint = attach_read_write_image(read_write_image)
            if configure_layout:
                configure_finder_layout(
                    mountpoint, layout_volume_name, app.name, extension.name
                )
            remove_forbidden_signing_metadata_and_verify(mountpoint / app.name)
            run("/usr/sbin/diskutil", "rename", mounted_device, final_volume_name)
            run("/usr/bin/hdiutil", "detach", mounted_device)
            mounted_device = None
        finally:
            if mounted_device is not None:
                # 只做普通精确卸载，不使用 force；失败时保留现场给调用方诊断。
                subprocess.run(
                    ["/usr/bin/hdiutil", "detach", mounted_device],
                    check=False,
                    stdout=subprocess.DEVNULL,
                    stderr=subprocess.DEVNULL,
                )

        run(
            "/usr/bin/hdiutil", "convert", str(read_write_image),
            "-format", "UDZO", "-imagekey", "zlib-level=9",
            "-ov", "-o", str(output),
        )


def thin_app(universal_app: Path, destination: Path, architecture: str) -> Path:
    """从已验证的 universal App 生成单架构 App，保留 universal Native Host。"""
    # Sparkle.framework 是标准的版本化 framework，顶层入口都是受签名保护的
    # symlink。跟随它们复制会把 framework 拍平，破坏 Sparkle 自身 bundle 结构。
    shutil.copytree(universal_app, destination, symlinks=True)
    binary = destination / "Contents/MacOS/LinkDigestApp"
    thinned = binary.with_name(f".{binary.name}.{architecture}.thin")
    run("/usr/bin/lipo", str(binary), "-thin", architecture, "-output", str(thinned))
    os.chmod(thinned, 0o755)
    os.replace(thinned, binary)
    actual = subprocess.check_output(["/usr/bin/lipo", "-archs", str(binary)], text=True).strip()
    if actual != architecture:
        raise RuntimeError(f"单架构切片校验失败：{binary} 是 {actual!r}，预期 {architecture!r}")

    # Native Host 的 SHA256SUMS 与 metadata 钉住 universal Mach-O；切片会破坏
    # 这个已验证包，故只验证复制后的原包仍完整，绝不重写其任何内容。
    verify_app_native_host(destination, stable_host.load_config(ROOT))
    return destination


def verify_signed_update_app(app: Path, app_config: dict, host_config: dict) -> None:
    host_name = f"LinkDigestNativeHost-{host_config['productVersion']}-macos-arm64"
    release_unit.exact_app_paths(
        app, host_name, app_config["iconFile"], signed=True
    )
    release_unit.validate_plist(app, app_config)
    release_unit.verify_sparkle_framework(app)
    release_unit.verify_third_party_licenses(app, ROOT)
    verify_app_native_host(app, host_config)
    app_architectures = subprocess.check_output(
        ["/usr/bin/lipo", "-archs", str(app / "Contents/MacOS/LinkDigestApp")],
        text=True,
    ).strip().split()
    if sorted(app_architectures) != sorted(stable_host.SUPPORTED_ARCHITECTURES):
        raise RuntimeError(f"Universal 更新 App 架构错误：{app_architectures!r}")
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", str(app))


def build_universal_update_archive(
    staged_app: Path,
    output: Path,
    work: Path,
    app_config: dict,
    host_config: dict,
    signing_identity: str | None = None,
    notary_keychain_profile: str | None = None,
) -> Path:
    update_root = work / "universal-update"
    update_root.mkdir()
    update_app = update_root / release_unit.APP_BUNDLE
    shutil.copytree(staged_app, update_app, symlinks=True)
    sign_and_verify_app(
        update_app, app_config["bundleIdentifier"], host_config, signing_identity
    )
    if notary_keychain_profile is not None:
        notarize_and_staple_app(
            update_app, work / "notary-universal-app", notary_keychain_profile
        )
    verify_signed_update_app(update_app, app_config, host_config)
    if output.exists():
        output.unlink()
    run(
        "/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent",
        str(update_app), str(output),
    )
    extraction = work / "update-archive-verification"
    extraction.mkdir()
    run("/usr/bin/ditto", "-x", "-k", str(output), str(extraction))
    verify_signed_update_app(extraction / release_unit.APP_BUNDLE, app_config, host_config)
    return output


def generate_signed_appcast(
    update_archive: Path,
    output: Path,
    work: Path,
    version: str,
    app_config: dict,
) -> Path:
    generate_appcast = SPARKLE_TOOLS / "generate_appcast"
    sign_update = SPARKLE_TOOLS / "sign_update"
    for tool in (generate_appcast, sign_update):
        if not tool.is_file() or not os.access(tool, os.X_OK):
            raise RuntimeError(f"Sparkle 发布工具不存在或不可执行：{tool}")
    release_notes = ROOT / "updates" / f"v{version}.md"
    if not release_notes.is_file():
        raise RuntimeError(f"更新说明不存在：{release_notes}")

    appcast_root = work / "appcast"
    appcast_root.mkdir()
    archive_copy = appcast_root / update_archive.name
    shutil.copy2(update_archive, archive_copy)
    shutil.copy2(release_notes, archive_copy.with_suffix(".md"))
    generated = appcast_root / "appcast.xml"
    release_base = f"https://github.com/Songxiaor/jizuo/releases/download/v{version}/"
    run(
        str(generate_appcast),
        "--download-url-prefix", release_base,
        "--link", f"https://github.com/Songxiaor/jizuo/releases/tag/v{version}",
        "--embed-release-notes",
        "--maximum-deltas", "0",
        "--versions", app_config["bundleVersion"],
        "-o", str(generated),
        str(appcast_root),
    )

    tree = ET.parse(generated)
    item = tree.find("./channel/item")
    if item is None:
        raise RuntimeError("appcast.xml 缺少更新条目")
    sparkle = f"{{{SPARKLE_NAMESPACE}}}"
    if item.findtext(f"{sparkle}version") != app_config["bundleVersion"]:
        raise RuntimeError("appcast.xml build 号不匹配")
    if item.findtext(f"{sparkle}shortVersionString") != version:
        raise RuntimeError("appcast.xml 短版本号不匹配")
    enclosure = item.find("enclosure")
    if enclosure is None:
        raise RuntimeError("appcast.xml 缺少下载 enclosure")
    expected_url = release_base + update_archive.name
    signature = enclosure.attrib.get(f"{sparkle}edSignature", "")
    if enclosure.attrib.get("url") != expected_url:
        raise RuntimeError("appcast.xml 下载 URL 不匹配")
    if enclosure.attrib.get("length") != str(update_archive.stat().st_size):
        raise RuntimeError("appcast.xml 更新包长度不匹配")
    try:
        decoded_signature = base64.b64decode(signature, validate=True)
    except ValueError as error:
        raise RuntimeError("appcast.xml Ed25519 签名不是规范 Base64") from error
    if len(decoded_signature) != 64:
        raise RuntimeError("appcast.xml Ed25519 签名长度错误")
    run(str(sign_update), "--verify", str(update_archive), signature)
    shutil.copy2(generated, output)
    return output


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output-dir", type=Path, default=ROOT / "dist",
                        help="DMG 的输出目录（默认 dist/，已在 .gitignore 里）")
    parser.add_argument("--version", required=True,
                        help="版本号，例如 0.2.6；必须与 config/app-release.json 一致。")
    parser.add_argument(
        "--ad-hoc",
        action="store_true",
        help="明确生成会被 Gatekeeper 拦截的本机测试包。",
    )
    parser.add_argument(
        "--signing-identity",
        help="正式分发使用的 Developer ID Application 完整身份。",
    )
    parser.add_argument(
        "--notary-keychain-profile",
        help="已由 notarytool store-credentials 保存到 Keychain 的凭据名称。",
    )
    parser.add_argument("--preview", action="store_true",
                        help="生成预览安装包，不生成稳定更新通道的 appcast。")
    args = parser.parse_args()
    signing_identity, notary_keychain_profile = release_signing_mode(
        args.ad_hoc, args.signing_identity, args.notary_keychain_profile
    )

    output_dir = args.output_dir.resolve()
    output_dir.mkdir(parents=True, exist_ok=True)
    config = stable_host.load_config(ROOT)
    app_config = release_unit.load_app_config(ROOT)
    if args.version != app_config["shortVersion"]:
        raise RuntimeError(
            f"--version 必须与 App 版本一致：传入 {args.version!r}，当前是 {app_config['shortVersion']!r}"
        )

    with tempfile.TemporaryDirectory(prefix="linkdigest-dmg-build.", dir="/private/tmp") as tmp:
        work = Path(tmp)
        print("→ 构建 universal 二进制（arm64 + x86_64）…")
        binary_root = build_universal(work)

        print("→ 导出崩溃符号表（dSYM）…")
        export_dsyms(
            binary_root,
            (app_config["executable"], "LinkDigestMCP", config["entrypoint"]),
            output_dir / "dSYMs",
        )

        print("→ 组装 native host…")
        # 目录名沿用 `-macos-arm64`,尽管二进制已是 universal:
        # 这个名字被浏览器的 Native Messaging manifest 以绝对路径写死,
        # 改名会让已安装的扩展立刻找不到 Host。release_unit 里的校验也钉死了它。
        host_package = create_host_package(
            binary_root, work, config, signing_identity
        )

        print("→ 组装 App bundle…")
        staged_app = work / release_unit.APP_BUNDLE
        release_unit.build_app_bundle(
            staged_app,
            binary_root / app_config["executable"],
            binary_root / config["resourceBundle"],
            host_package,
            app_config,
            ROOT,
        )
        for executable in (app_config["executable"], "LinkDigestMCP"):
            strip_symbols(staged_app / "Contents/MacOS" / executable)
        release_unit.verify_app(staged_app, None, ROOT, app_config)
        print("→ 准备内置浏览器扩展…")
        staged_extension = work / "汲作浏览器扩展"
        shutil.copytree(
            staged_app / "Contents/Resources" / release_unit.BROWSER_EXTENSION_DIRECTORY,
            staged_extension,
            symlinks=False,
        )

        print("→ 生成 Universal 归档…")
        update_archive = output_dir / f"Jizuo-{args.version}-macOS-Universal.zip"
        build_universal_update_archive(
            staged_app,
            update_archive,
            work,
            app_config,
            config,
            signing_identity,
            notary_keychain_profile,
        )
        outputs = [update_archive]
        if not args.preview:
            appcast = output_dir / "appcast.xml"
            generate_signed_appcast(
                update_archive, appcast, work, args.version, app_config
            )
            outputs.append(appcast)
        editions = [
            ("arm64", "Apple Silicon", "Apple-Silicon"),
            ("x86_64", "Intel", "Intel"),
        ]
        for architecture, edition, filename_edition in editions:
            print(f"→ 生成 {edition} App 与 DMG…")
            architecture_root = work / architecture
            architecture_root.mkdir()
            architecture_app = thin_app(
                staged_app,
                architecture_root / release_unit.APP_BUNDLE,
                architecture,
            )
            sign_and_verify_app(
                architecture_app,
                app_config["bundleIdentifier"],
                config,
                signing_identity,
            )
            if notary_keychain_profile is not None:
                notarize_and_staple_app(
                    architecture_app,
                    work / f"notary-{architecture}-app",
                    notary_keychain_profile,
                )
            dmg = output_dir / f"Jizuo-{args.version}-macOS-{filename_edition}.dmg"
            build_dmg(
                architecture_app,
                staged_extension,
                dmg,
                args.version,
                app_config["appDisplayName"],
                edition,
                developer_id_signed=signing_identity is not None,
                configure_layout=not args.preview,
            )
            if signing_identity is not None and notary_keychain_profile is not None:
                sign_notarize_and_staple_dmg(
                    dmg, signing_identity, notary_keychain_profile
                )
            outputs.append(dmg)

    checksums = output_dir / "SHA256SUMS.txt"
    checksum_lines = []
    for artifact in sorted(outputs, key=lambda path: path.name):
        digest = hashlib.sha256(artifact.read_bytes()).hexdigest()
        checksum_lines.append(f"{digest}  {artifact.name}\n")
    checksums.write_text("".join(checksum_lines), encoding="utf-8")
    outputs.append(checksums)

    for artifact in outputs:
        size_mb = artifact.stat().st_size / 1024 / 1024
        print(f"\n完成: {artifact}  ({size_mb:.1f} MB)")
    if signing_identity is None:
        print("提醒: 当前是 ad-hoc 测试包，下载方首次打开会被 Gatekeeper 拦截。")
    else:
        print("正式分发校验完成: Developer ID、hardened runtime、公证与 stapling 均已通过。")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
