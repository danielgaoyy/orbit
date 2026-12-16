import type { MessageKey } from "../../lib/i18n/locales/en.ts";
import { SHORTCUT_ACTIONS } from "../../lib/shortcut-registry.ts";
import type { SettingsPage } from "./settings-nav.ts";

// The label key is also the data-setting-id of the rendered row. Search reads each label
// in all three locales; the last column covers terms users know from other tools or CLIs.
type SettingEntry = readonly [target: SettingsPage, label: MessageKey, keywords: string];

export const SETTING_ENTRIES = [
  ["general", "settings.language", "locale interface language 言語 语言 日本語 中文 english"],
  ["general", "settings.setupGuide", "onboarding walkthrough first run 入门向导 セットアップ 初期設定"],
  ["general", "settings.sendWithEnter", "send shortcut enter to send composer submit 发送快捷键 回车发送 送信ショートカット エンターキー"],
  ["general", "settings.activeTurnSendBehavior", "while agent is running queue steer follow up interrupt 排队发送 引导发送 代理运行时 ステア キュー 実行中"],
  ["general", "settings.defaultPermissionMode", "default permission mode full access accept edits auto personal agent 默认权限 完全访问 自动批准 デフォルト権限"],
  ["general", "settings.appVersion", "check for updates app desktop version 版本升级 バージョン更新"],
  ["general", "securityOps.migrationGroup", "external ide migration import settings IDE 迁移 移行"],
  ["general", "securityOps.migrationSourceTitle", "migration source external ide 迁移来源 移行元"],
  ["general", "securityOps.migrationConflictTitle", "migration conflict strategy 冲突策略 競合"],

  ["appearance", "settings.groupTheme", "system light dark color scheme 主题 暗色 ダーク ライト テーマ"],
  ["appearance", "settings.windowZoom", "zoom scale window actual size 缩放 放大 缩小 窗口缩放 ズーム 拡大 縮小"],
  ["appearance", "settings.conversationTextSize", "font size text size conversation reading prose 字号 对话文字 字体大小 文字サイズ フォントサイズ"],
  ["appearance", "settings.codeTextSize", "code font size monospace editor diff terminal 代码字号 等宽 代码文字 コード 文字サイズ 等幅"],
  ["appearance", "settings.uiFont", "interface font typeface sans ui 界面字体 字体 フォント 書体"],
  ["appearance", "settings.contentFont", "conversation font typeface serif reading 对话字体 字体 衬线 会話フォント フォント"],
  ["appearance", "settings.codeFont", "code font monospace typeface terminal editor 代码字体 等宽 字体 コードフォント 等幅 フォント"],
  ["appearance", "settings.diffLayout", "git code review diff layout unified split 统一 分栏 差分 並列"],
  ["appearance", "settings.stepDisplay", "step display coalesce exploration thinking tool steps collapse expand active 折叠步骤 展开折叠步骤 思考 工具 仅展开当前 ステップ 折りたたみ 展開"],
  ["appearance", "settings.composerFooter", "composer footer status bar telemetry tps tokens per second ttft cache cost quota branch context 底部栏 遥测 速度 令牌 缓存 费用 额度 配额 分支 上下文 フッター 速度 トークン キャッシュ コスト クォータ ブランチ コンテキスト"],

  ["workspace", "settings.isolateWorktrees", "git isolate worktree 隔离 工作树 分離 作業ツリー"],
  ["workspace", "settings.branchPrefix", "worktree branch prefix git 分支前缀 ブランチ接頭辞"],
  ["workspace", "settings.externalEditor", "external ide vscode cursor zed 外部编辑器 エディタ"],
  ["lsp", "settings.subTabLsp", "language server lsp rust-analyzer typescript diagnostics 语言服务器 言語サーバー"],

  ["shortcuts", "settings.searchShortcutsPlaceholder", "keybindings hotkeys filter 查找快捷键 ショートカット検索"],
  ...SHORTCUT_ACTIONS.map(({ labelKey, defaultChord }): SettingEntry => ["shortcuts", labelKey, defaultChord]),

  ["notifications", "settings.desktopNotificationPermission", "desktop notification permissions 系统通知 通知許可"],
  ["notifications", "settings.notifyApproval", "approval notification 审批通知 承認通知"],
  ["notifications", "settings.notifyTurnComplete", "turn complete notification 回合结束 ターン完了"],
  ["notifications", "settings.notifyAgentError", "agent error notification 出错通知 エラー通知"],
  ["notifications", "settings.notifyGoalFinished", "goal finished notification 目标完成 目標完了"],
  ["notifications", "settings.notificationSoundTitle", "notification sound chime 声音 音"],
  ["notifications", "settings.notifyQuietHours", "desktop quiet hours do not disturb 免打扰 勿扰 おやすみ"],

  ["voice", "voice.enableTitle", "dictation speech voice control 语音听写 音声入力"],
  ["voice", "voice.microphoneTitle", "input microphone audio device airpods 麦克风 音频输入 マイク 入力デバイス"],
  ["voice", "voice.languageTitle", "dictation language 识别语言 認識言語"],
  ["voice", "voice.autoSpeakTitle", "read aloud speak responses 朗读 音声読み上げ"],

  ["cloud_sync", "settings.cloudSyncTitle", "encrypted sync status orbit cloud 云同步状态 クラウド同期"],
  ["cloud_sync", "settings.signInGithub", "github google authentication sign in oauth 登录 ログイン"],
  ["cloud_sync", "settings.linkDeviceQr", "one scan device link qr code 扫码关联 デバイスリンク"],
  ["cloud_sync", "settings.cloudAutoSync", "automatic sync changes 自动同步 自動同期"],
  ["cloud_sync", "settings.cloudHeadless", "auto register headless server 自动注册无头服务器 ヘッドレス登録"],
  ["cloud_sync", "settings.fleetNetworkTitle", "automatic fleet network 自动组网 自動ネットワーク"],
  ["cloud_sync", "settings.cloudSyncAdvancedTitle", "security passphrase vault recovery 口令 暗号化パスフレーズ"],

  ["hosts", "settings.checkForUpdates", "fleet upgrade sync all daemon versions 集群升级 一括更新"],
  ["hosts", "settings.fleetConnectHost", "add connect remote host ssh pairing 连接远程主机 リモートホストを接続"],
  ["connection", "settings.mobilePairing", "pairing qr phone mobile device 手机配对 端末ペアリング"],
  ["connection", "settings.advancedRelayTitle", "advanced relay ssh cloudflare tunnel 中继 隧道 リレー トンネル"],
  ["connection", "settings.agentMesh", "connected hosts mesh peer network 主机互联 ピアメッシュ"],
  ["connection", "settings.fleetRemoveHost", "forget remove disconnect host 移除主机 ホスト削除"],
  ["data_diagnostics", "securityOps.diagTitle", "export diagnostic bundle troubleshooting logs 导出诊断包 診断ログ"],
  ["archived", "dataOps.archive", "restore archived threads delete 归档 对话恢复 アーカイブ 復元"],

  ["agents", "settings.agentInstalledClis", "agent cli harness update upgrade models refresh provider installed 已安装 一键更新 升级 模型刷新 CLI 更新 一覧"],
  ["agents", "settings.agentMcpInjector", "built in orbit mcp orchestration 内置编排 オーケストレーション"],
  ["agents", "settings.agentKeepAwake", "keep awake prevent sleep 保持唤醒 スリープ抑止"],
  ["agents", "settings.agentIdleCleanup", "idle runtime cleanup timeout 空闲清理 アイドルクリーンアップ"],
  ["agents", "settings.agentAutoResume", "auto resume daemon startup 自动恢复 自動再開"],
  ["agents", "settings.orchestratorModel", "orchestrator planner model architecture review routing recommended pull latest subagent 规划模型 编排 模型路由 推荐配置 拉取最新 子代理 オーケストレーター モデル 推奨"],
  ["agents", "settings.executorModel", "executor model coding debug verification routing 执行模型 编程 调试 エグゼキューター モデル"],
  ["agents", "settings.agentProfiles", "agent profiles presets 配置档 プロファイル"],
  ["router", "settings.personalAgentChooseHost", "personal agent router hermes host selection 个人代理 主机选择 ホスト選択"],
  ["router", "settings.hermesSource", "Hermes sign in provider models OAuth API key 登录方式 模型 服务商 ログイン モデル"],
  ["router", "settings.personalAgentEngineLabel", "personal router engine hermes 引擎 エンジン"],
  ["router", "settings.personalAgentAdvancedOptions", "personal router webhook bridge guardian 高级选项 詳細設定"],

  ["guardian", "guardian.groupPolicy", "guardian policy permissions approval 审批策略 ガーディアン ポリシー"],
  ["guardian", "guardian.enableTitle", "enable guardian auto approval 自动审批 自動承認"],
  ["guardian", "guardian.thresholdTitle", "auto approve threshold risk 审批阈值 承認しきい値"],
  ["guardian", "guardian.readOnlyTitle", "read only workspace tools 只读工具 読み取り専用"],
  ["guardian", "guardian.workspaceTestsTitle", "workspace build lint test commands 构建测试 ビルドテスト"],
  ["guardian", "guardian.tier2Title", "secondary review medium risk 中风险复核 中リスク再審査"],
  ["guardian", "guardian.groupCustomRules", "trusted prefixes blocked patterns 自定义规则 カスタムルール"],
  ["guardian", "guardian.groupRecentDecisions", "guardian decisions history 审批历史 最近の判定"],
  ["guardian", "permissionRules.sectionTitle", "tool permission rules allow deny 工具权限 允许 拒绝 ツール権限"],
  ["guardian", "securityOps.sandboxModeTitle", "os sandbox mode isolation 沙箱策略 サンドボックス"],
  ["guardian", "securityOps.auditChainTitle", "verify export cryptographic audit chain 审计链验证 監査ログ"],

  ["usage", "usage.dailyUsage", "7d 30d costs tokens chart activity 用量图表 トークン使用量"],
  ["usage", "usage.quotas", "quota capacity burn pace forecast depletion 额度 消耗预测 割当 予測"],
  ["usage", "usage.hermesAccounts", "hermes sign in login oauth api key credentials accounts switch 登录 凭据 切换账号 ログイン 認証"],

  ["instructions", "settings.subTabInstructions", "AGENTS.md CLAUDE.md instruction files 规则文件 指示ファイル"],
  ["instructions", "context.workspace", "instructions workspace project cwd 项目选择 ワークスペース選択"],
  ["instructions", "context.copyMerged", "copy merged instructions 复制合并指令 統合した指示をコピー"],
  ["rules", "settings.subTabRules", ".orbit/rules path rules glob .cursor/rules 路径规则 パスルール"],
  ["rules", "context.ruleBudget", "path rules token budget 令牌预算 トークン予算"],
  ["memory", "memory.title", "project memory conventions facts 项目记忆 プロジェクトメモリ"],
  ["memory", "memory.searchPlaceholder", "recall search project memories 检索记忆 メモリ検索"],

  ["mcp", "settings.subTabMcp", "mcp servers model context protocol 服务配置 MCP サーバー"],
  ["mcp", "devTools.scope", "mcp scope global user project .mcp.json 全局 项目 スコープ"],
  ["mcp", "devTools.addServer", "add mcp server stdio http transport 添加服务器 サーバー追加"],
  ["hooks", "hooks.title", "lifecycle hook pretooluse posttooluse 生命周期钩子 ライフサイクルフック"],
  ["hooks", "hooks.addHook", "create lifecycle hook 新增钩子 フック追加"],
  ["hooks", "devTools.recentRuns", "hook execution history logs 执行记录 実行履歴"],

  ["skills", "settings.agentBundledSkills", "builtin orchestration skills orbit advisor committee 编排技能 内蔵スキル"],
  ["skills", "managedSkills.title", "SKILL.md workflows agent skills 自定义技能 エージェントスキル"],
  ["skills", "managedSkills.create", "create skill 创建技能 スキル作成"],
  ["skills", "managedSkills.import", "import skill install path markdown 导入技能 スキルをインポート"],
  ["plugins", "plugins.title", "wasm plugins extensions 插件 プラグイン"],
  ["plugins", "plugins.installSection", "install wasm plugin 安装插件 プラグインをインストール"],

  ["channels", "im.configuredChannels", "channel connections lark feishu telegram slack discord wechat 飞书 渠道 チャネル"],
  ["channels", "im.addChannel", "add channel bot webhook 添加机器人 チャネル追加"],
] as const satisfies readonly SettingEntry[];
