#!/bin/bash
#
# MicWatch 打包与安装脚本
#
# SwiftPM 产出的只是裸可执行文件，不能作为菜单栏 App 运行：
# 缺少 Info.plist 的 LSUIElement=1 就会显示 Dock 图标，
# 缺少 bundle identifier 也会导致 UNUserNotificationCenter 无法弹通知。
# 所以这里把可执行文件组装成标准 .app bundle。
#
# 用法：
#   ./build-app.sh            # 编译并打包到 build/MicWatch.app
#   ./build-app.sh open       # 打包后直接打开
#   ./build-app.sh run        # 打包后打开并输出日志
#   ./build-app.sh install    # 打包后安装到 /Applications
#   ./build-app.sh dmg        # 打包后生成 build/MicWatch.dmg
#   ./build-app.sh release    # 打包 + 安装 + 生成 DMG
#
# 架构说明：目标平台是 **Intel x86_64**。
# 本机即 Intel，SwiftPM 默认产物就是 x86_64 原生，无需任何转换。
# （arm64 交叉编译也已验证可行，如需 Universal 二进制：
#   swift build -c release --arch arm64 && lipo -create <x86_64> <arm64> -output <fat>）
#
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="MicWatch"
BUNDLE_ID="com.micwatch.app"
BUILD_DIR="$ROOT/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
DMG_PATH="$BUILD_DIR/$APP_NAME.dmg"
INSTALL_DIR="/Applications"
STAGING_DIR="$BUILD_DIR/dmg-staging"
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
ICNS_PATH="$BUILD_DIR/AppIcon.icns"
ICON_GENERATOR="$ROOT/Tools/make-appicon.swift"

cd "$ROOT"

echo "==> 编译（release，x86_64）"
# SwiftPM 的 sandbox 在受限环境下会失败，这里显式关闭
swift build -c release --disable-sandbox

BIN_PATH="$(swift build -c release --disable-sandbox --show-bin-path)/$APP_NAME"
if [ ! -f "$BIN_PATH" ]; then
    echo "错误：找不到可执行文件 $BIN_PATH" >&2
    exit 1
fi

# 架构校验：装错架构会导致「打开即退出」，这里提前拦下来
ARCH="$(lipo -archs "$BIN_PATH" 2>/dev/null || echo unknown)"
echo "==> 产物架构：$ARCH"
if [ "$ARCH" != "x86_64" ]; then
    echo "错误：期望 x86_64，实际为 $ARCH" >&2
    exit 1
fi

echo "==> 生成 App 图标"
# 图标由 Tools/make-appicon.swift 用 CoreGraphics 矢量绘制，
# 输出各尺寸 PNG 后用 iconutil 合成 .icns。
# 每次打包都重新生成：改图形只需改那一个 Swift 文件，不必手动处理二进制资源。
rm -rf "$ICONSET_DIR" "$ICNS_PATH"
if [ ! -f "$ICON_GENERATOR" ]; then
    echo "警告：找不到图标生成器 $ICON_GENERATOR，跳过图标" >&2
else
    # 图标生成器是独立 Swift 脚本，单独编译到临时目录，不污染工程
    ICON_BIN="$(mktemp -d)/make-appicon"
    if swiftc -O "$ICON_GENERATOR" -o "$ICON_BIN" 2>/dev/null; then
        "$ICON_BIN" "$ICONSET_DIR" >/dev/null
        if iconutil -c icns "$ICONSET_DIR" -o "$ICNS_PATH" 2>/dev/null; then
            echo "    图标已生成：$ICNS_PATH ($(du -h "$ICNS_PATH" | cut -f1))"
        else
            echo "警告：iconutil 合成失败，跳过图标" >&2
        fi
    else
        echo "警告：图标生成器编译失败，跳过图标" >&2
    fi
fi

echo "==> 组装 .app bundle"
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"
cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

# 放入图标资源
if [ -f "$ICNS_PATH" ]; then
    cp "$ICNS_PATH" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
    echo "    已复制 AppIcon.icns 到 Resources/"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>MicWatch</string>
    <key>CFBundleIdentifier</key>
    <string>com.micwatch.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>MicWatch</string>
    <key>CFBundleDisplayName</key>
    <string>MicWatch</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>MicWatch</string>
</dict>
</plist>
PLIST

echo "==> 签名（ad-hoc）"
# ad-hoc 签名足以让本地运行的 App 正常申请通知权限。
# 注意：每次重新编译后签名身份会变化，系统可能要求重新授权通知。
codesign --force --deep --sign - "$APP_BUNDLE" 2>/dev/null || {
    echo "警告：签名失败，App 仍可运行但通知权限可能异常" >&2
}

echo "==> 完成：$APP_BUNDLE"

# ---------------------------------------------------------------------------
# 子命令
# ---------------------------------------------------------------------------

# 安装到 /Applications
do_install() {
    echo ""
    echo "==> 安装到 $INSTALL_DIR"
    if [ ! -d "$INSTALL_DIR" ]; then
        echo "错误：$INSTALL_DIR 不存在" >&2
        return 1
    fi

    # 已在运行则先退出，避免覆盖正在使用的 bundle
    if pgrep -f "$INSTALL_DIR/$APP_NAME.app/Contents/MacOS/$APP_NAME" >/dev/null 2>&1; then
        echo "    正在运行的实例已退出"
        pkill -f "$INSTALL_DIR/$APP_NAME.app/Contents/MacOS/$APP_NAME" 2>/dev/null || true
        sleep 1
    fi

    # 用 ditto 保留符号链接与扩展属性，比 cp -R 可靠
    rm -rf "$INSTALL_DIR/$APP_NAME.app"
    ditto "$APP_BUNDLE" "$INSTALL_DIR/$APP_NAME.app"

    # 装完再签一次，确保拷贝后的 bundle 签名有效
    codesign --force --deep --sign - "$INSTALL_DIR/$APP_NAME.app" 2>/dev/null || {
        echo "警告：安装后重新签名失败" >&2
    }

    # 校验
    local installed_arch
    installed_arch="$(lipo -archs "$INSTALL_DIR/$APP_NAME.app/Contents/MacOS/$APP_NAME" 2>/dev/null || echo unknown)"
    if [ "$installed_arch" != "x86_64" ]; then
        echo "错误：安装后架构异常（$installed_arch）" >&2
        return 1
    fi
    echo "    架构：$installed_arch ✅"

    if codesign --verify "$INSTALL_DIR/$APP_NAME.app" 2>/dev/null; then
        echo "    签名：有效 ✅"
    else
        echo "    签名：校验失败（不影响本机运行）" >&2
    fi

    echo "    安装位置：$INSTALL_DIR/$APP_NAME.app"
    echo ""
    echo "==> 启动"
    open "$INSTALL_DIR/$APP_NAME.app"
    echo "    已启动。菜单栏右侧会出现波形图标，点它打开面板。"
}

# 生成 DMG
do_dmg() {
    echo ""
    echo "==> 生成 DMG"
    rm -rf "$STAGING_DIR"
    mkdir -p "$STAGING_DIR"

    # DMG 里放 app + 「应用程序」软链接，双击后拖过去即安装
    ditto "$APP_BUNDLE" "$STAGING_DIR/$APP_NAME.app"
    ln -s /Applications "$STAGING_DIR/Applications"

    rm -f "$DMG_PATH"
    # -srcfolder 挂载目录，-volname 卷名，-format UDZO 生成压缩只读映像
    hdiutil create \
        -volname "$APP_NAME" \
        -srcfolder "$STAGING_DIR" \
        -ov -format UDZO \
        "$DMG_PATH" >/dev/null

    rm -rf "$STAGING_DIR"

    echo "    DMG：$DMG_PATH"
    echo "    大小：$(du -h "$DMG_PATH" | cut -f1)"
    echo ""
    echo "    双击 DMG → 把 MicWatch 拖进「应用程序」→ 即可运行。"
    echo "    注意：当前是 ad-hoc 签名，Gatekeeper 可能拦截。"
    echo "    首次打开请：右键点 App → 选「打开」→ 再点「打开」。"
}

case "${1:-}" in
    open)
        open "$APP_BUNDLE"
        ;;
    run)
        open "$APP_BUNDLE"
        LOG_FILE="$HOME/Library/Application Support/MicWatch/micwatch.log"
        echo "日志：$LOG_FILE"
        ;;
    install)
        do_install
        ;;
    dmg)
        do_dmg
        ;;
    release)
        do_install
        do_dmg
        ;;
    *)
        echo "运行：open \"$APP_BUNDLE\""
        echo "安装：./build-app.sh install"
        echo "打包：./build-app.sh dmg"
        ;;
esac
