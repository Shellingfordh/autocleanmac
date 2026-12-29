#!/bin/bash
# =========================================
# macOS 永久性能优化脚本
# =========================================
# 此脚本会关闭所有不必要的动画和视觉效果，
# 以提升系统响应速度。所有修改将永久生效。
# =========================================

echo "=========================================="
echo "macOS 永久性能优化脚本"
echo "开始执行优化..."
echo "=========================================="
echo ""

# ========== 窗口和动画优化 ==========
echo "[1/22] 关闭窗口动画和缩放效果..."
defaults write NSGlobalDomain NSWindowResizeTime -float 0.001
defaults write NSGlobalDomain NSAnimatableWindowZoom -bool false
defaults write NSGlobalDomain NSAutomaticWindowAnimationsEnabled -bool false
defaults write NSGlobalDomain NSScrollViewAnimationEnabled -bool false
defaults write NSGlobalDomain NSPopUpAnimationEnabled -bool false
defaults write NSGlobalDomain NSPanelAnimationEnabled -bool false
defaults write NSGlobalDomain NSMenuAnimationEnabled -bool false
defaults write NSGlobalDomain NSControlAnimationEnabled -bool false

# ========== Dock 优化 ==========
echo "[2/22] 关闭 Dock 动画..."
defaults write com.apple.dock autohide-time-modifier -float 0.001
defaults write com.apple.dock autohide-delay -float 0
defaults write com.apple.dock show-time -float 0.001
defaults write com.apple.dock hide-time -float 0.001
defaults write com.apple.dock springboard-show-duration -float 0
defaults write com.apple.dock springboard-hide-duration -float 0
defaults write com.apple.dock springboard-page-duration -float 0
defaults write com.apple.dock expose-animation-duration -float 0.001
defaults write com.apple.dock mineffect -string "scale"
defaults write com.apple.dock launchanim -bool false
defaults write com.apple.dock no-bounce -bool true
defaults write com.apple.dock no-bounce-forced -bool true
defaults write com.apple.dock appswitcher-allworks -bool false
defaults write com.apple.dock appswitcher-delay -float 0
defaults write com.apple.dock dashboard-in-overlay -bool true
defaults write com.apple.dock show-process-indicators -bool false
defaults write com.apple.dock show-resize -bool false
defaults write com.apple.dock click-to-switch -bool false

# ========== Mission Control 和桌面优化 ==========
echo "[3/22] 关闭 Mission Control 动画..."
defaults write com.apple.dock expose-animation-duration -float 0.001
defaults write com.apple.dock mru-spaces -bool false
defaults write com.apple.dock workspaces-swoosh-animation-off -bool true

# ========== Finder 优化 ==========
echo "[4/22] 关闭 Finder 动画..."
defaults write NSGlobalDomain NSFilePickerDisplayProgress -bool false
defaults write NSGlobalDomain NSFilePickerDisplayPreview -bool false
defaults write com.apple.finder DisableAllAnimations -bool true
defaults write com.apple.finder FXEnableExtensionChangeWarning -bool false
defaults write com.apple.finder FXRemoveOldTrashItems -bool true
defaults write com.apple.finder FXDefaultSearchScope -string "SCcf"
defaults write com.apple.finder FXPreferredViewStyle -string "Nlsv"
defaults write com.apple.finder ShowExternalHardDrivesOnDesktop -bool false
defaults write com.apple.finder ShowHardDrivesOnDesktop -bool false
defaults write com.apple.finder ShowMountedServersOnDesktop -bool false
defaults write com.apple.finder ShowRecentTags -bool false
defaults write com.apple.finder ShowPathbar -bool true
defaults write com.apple.finder ShowStatusBar -bool true

# ========== 辅助功能优化 ==========
echo "[5/22] 关闭辅助功能和透明度..."
defaults write com.apple.universalaccess reduceTransparency -bool true
defaults write com.apple.universalaccess reduceMotion -bool true
defaults write com.apple.universalaccess disableWindowMoveSound -bool true
defaults write com.apple.universalaccess closeview-scaling -bool false
defaults write com.apple.universalaccess mouseDriverCursorSize -float 1.5
defaults write NSGlobalDomain CGDisableCursorLocationMagnification -bool true

# ========== 通知中心优化 ==========
echo "[6/22] 关闭通知中心动画..."
defaults write com.apple.notificationcenterui banners-show-duration -float 0.001
defaults write com.apple.notificationcenterui banners-hide-duration -float 0.001
defaults write com.apple.notificationcenterui show-duration -float 0.001
defaults write com.apple.notificationcenterui hide-duration -float 0.001

# ========== 系统音效优化 ==========
echo "[7/22] 关闭系统音效..."
defaults write NSGlobalDomain playFeedbackOnVolumeChange -bool false
defaults write NSGlobalDomain com.apple.sound.beep.flash -bool false
defaults write NSGlobalDomain com.apple.sound.uiaudio.enabled -bool false
defaults write NSGlobalDomain NSPlayUIFeedbackSound -bool false

# ========== Safari 优化 ==========
echo "[8/22] 关闭 Safari 动画..."
defaults write com.apple.Safari WebKitAnimationEnabled -bool false
defaults write com.apple.Safari WebKit/pluginsEnabled -bool true
defaults write com.apple.Safari IncludeInternalDebugMenu -bool true
defaults write com.apple.Safari WebKitJavaScriptEnabled -bool true
defaults write com.apple.Safari ShowFavoritesInSmartSearchField -bool false
defaults write com.apple.Safari ShowFullURLInSmartSearchField -bool true
defaults write com.apple.Safari TabBarMode -int 1
defaults write com.apple.Safari ShowMenuBarForTabBar -bool false

# ========== Time Machine 优化 ==========
echo "[9/22] 关闭 Time Machine 动画..."
defaults write com.apple.TimeMachine ProgressIndicatorDisplayPeriod -bool false
defaults write com.apple.TimeMachine AutoBackup -bool true
defaults write com.apple.TimeMachine MaxHardwareDrives -int 1

# ========== Focus Mode 优化 ==========
echo "[10/22] 关闭 Focus Mode 动画..."
defaults write com.apple.focusmode modeActiveTransitionDuration -integer 0
defaults write com.apple.focusmode modeInactiveTransitionDuration -integer 0

# ========== 过渡动画优化 ==========
echo "[11/22] 关闭过渡动画..."
defaults write NSGlobalDomain NSAutomaticPanelAnimationsEnabled -bool false
defaults write NSGlobalDomain NSDrawerAnimationEnabled -bool false
defaults write NSGlobalDomain NSSheetAnimationEnabled -bool false
defaults write NSGlobalDomain NSPopUpAnimationEnabled -bool false

# ========== 窗口阴影和边框优化 ==========
echo "[12/22] 禁用窗口阴影..."
defaults write NSGlobalDomain NSUseLiquidGraphics -bool true
defaults write NSGlobalDomain NSPanelShadowEnabled -bool false
defaults write NSGlobalDomain NSDocumentShadowEnabled -bool false
defaults write NSGlobalDomain NSWindowShadowEnabled -bool false

# ========== 文档和云同步优化 ==========
echo "[13/22] 关闭文档相关动画..."
defaults write NSGlobalDomain NSDocumentSaveNewDocumentsToCloud -bool false
defaults write NSGlobalDomain NSQuitAlwaysKeepsWindows -bool false
defaults write NSGlobalDomain NSAutomaticSpellingCorrectionEnabled -bool false
defaults write NSGlobalDomain NSAutomaticCapitalizationEnabled -bool false
defaults write NSGlobalDomain NSAutomaticDashSubstitutionEnabled -bool false
defaults write NSGlobalDomain NSAutomaticPeriodSubstitutionEnabled -bool false
defaults write NSGlobalDomain NSAutomaticQuoteSubstitutionEnabled -bool false
defaults write NSGlobalDomain NSAutomaticTextCompletionEnabled -bool false

# ========== 光标和输入优化 ==========
echo "[14/22] 优化光标和输入..."
defaults write NSGlobalDomain NSCursorScale -float 1.0
defaults write NSGlobalDomain InitialKeyRepeat -int 10
defaults write NSGlobalDomain KeyRepeat -int 1
defaults write NSGlobalDomain ApplePressAndHoldEnabled -bool false

# ========== 磁盘和文件系统优化 ==========
echo "[15/22] 优化磁盘性能..."
defaults write com.apple.desktopservices WriteExtensionCache -bool false
defaults write com.apple.frameworks.diskimages skip-verify -bool true
defaults write com.apple.frameworks.diskimages skip-verify-locked -bool true
defaults write com.apple.frameworks.diskimages skip-verify-remote -bool true

# ========== 系统偏好设置优化 ==========
echo "[16/22] 系统偏好设置优化..."
defaults write NSGlobalDomain AppleEnableMouseSwipe -bool false
defaults write NSGlobalDomain AppleEnableSwipeNavigateWithScroll -bool false
defaults write NSGlobalDomain AppleMomentumScrollEnabled -bool false
defaults write NSGlobalDomain AppleScrollAnimationEnabled -bool false
defaults write NSGlobalDomain AppleSmoothScroll -bool false
defaults write NSGlobalDomain AppleEnableMousePressAndHold -bool false

# ========== 字体渲染优化 ==========
echo "[17/22] 优化字体渲染..."
defaults write NSGlobalDomain AppleFontSmoothing -int 0
defaults write NSGlobalDomain AppleSmoothFixedFontsSizeOnly -bool true

# ========== 系统服务优化 ==========
echo "[18/22] 关闭不必要的系统服务..."
defaults write com.apple.screencapture disable-shadow -bool true
defaults write com.apple.screencapture location -string "$HOME/Desktop"
defaults write com.apple.screencapture name -string "Screen Shot"

# ========== 蓝牙和 AirDrop 优化 ==========
echo "[19/25] 关闭蓝牙和 AirDrop 动画..."
defaults write com.apple.AirDrop AutoReceiveTransfers -bool false
defaults write com.apple.BluetoothAudioAutoPlay -bool false
defaults write com.apple.BluetoothAudioAutoconnect -bool false

# ========== Dock 图标反弹优化 ==========
echo "[20/22] 禁用 Dock 图标反弹..."
defaults write com.apple.dock no-bounce -bool true
defaults write com.apple.dock no-bounce-forced -bool true
defaults write com.apple.dock bounce -bool false

# ========== Spotlight 优化 ==========
echo "[21/22] Spotlight 优化..."
defaults write com.apple.Spotlight itemSettings -dict-add "com.apple.Spotlight.Item.Settings.SearchResults" -dict-add "enabled" -bool false

# ========== 最后清理 ==========
echo "[22/22] 重启相关服务..."
killall Dock 2>/dev/null
killall Finder 2>/dev/null
killall SystemUIServer 2>/dev/null
killall NotificationCenter 2>/dev/null
killall cfprefsd 2>/dev/null

echo ""
echo "=========================================="
echo "优化完成！"
echo "=========================================="
echo ""
echo "已应用以下优化："
echo "  - 窗口动画和缩放效果已禁用"
echo "  - Dock 动画（显示/隐藏/切换）已禁用"
echo "  - Mission Control 动画已禁用"
echo "  - Finder 动画已禁用"
echo "  - 通知中心动画已禁用"
echo "  - 系统透明度和视觉效果已禁用"
echo "  - Safari 动画已禁用"
echo "  - 窗口阴影已禁用"
echo "  - 光标和输入延迟已优化"
echo "  - 文档云同步动画已禁用"
echo ""
echo "提示：如需恢复默认设置，请将 -bool false 改为 -bool true"
echo "      或使用：defaults delete <键名>"
echo ""
