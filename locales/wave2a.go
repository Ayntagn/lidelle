package locales

import (
	"fmt"
	"strings"

	"github.com/egoist/mygo/i18n"
)

type Wave2AMessage uint8

const (
	SignatureHelp Wave2AMessage = iota
	QuickFix
	RelatedFile
	AddCursorsToLineEnds
	EditorConfig
	MinifyJSON
	SignatureHelpUnavailable
	SignatureHelpNone
	SignatureHelpFailed
	SignatureHelpOverload
	QuickFixUnavailable
	QuickFixNone
	QuickFixFailed
	QuickFixPreferred
	QuickFixDisabled
	QuickFixCommand
	QuickFixForeign
	QuickFixResource
	QuickFixUnsupported
	QuickFixStale
	QuickFixInvalid
	QuickFixNoEdit
	RelatedFileUnavailable
	RelatedFileNone
	RelatedFileOffline
	RelatedFileFailed
	RelatedFilePick
	LineEndCursorsUnavailable
	LineEndCursorsLimit
	MinifyJSONUnavailable
	MinifyJSONTooLarge
	MinifyJSONInvalid
	EditorConfigUnavailable
	EditorConfigEnabled
	EditorConfigDisabled
	EditorConfigCharsetMismatch
	EditorConfigPrefTitle
	EditorConfigPrefDescription
	wave2aMessageCount
)

// The messages are static data in en, zh-Hans and ja order. Looking up a
// Wave 2A label needs no new catalog registration or message cache.
var wave2aMessages = [wave2aMessageCount][3]string{
	SignatureHelp:               {"Signature Help", "参数签名提示", "シグネチャ ヘルプ"},
	QuickFix:                    {"Quick Fix…", "快速修复…", "クイック修正…"},
	RelatedFile:                 {"Go to Related File", "跳转到关联文件", "関連ファイルに移動"},
	AddCursorsToLineEnds:        {"Add Cursors to Line Ends", "在行尾添加光标", "行末にカーソルを追加"},
	EditorConfig:                {"Use EditorConfig for This Folder", "对此文件夹使用 EditorConfig", "このフォルダーで EditorConfig を使用"},
	MinifyJSON:                  {"Minify JSON", "压缩 JSON", "JSON を圧縮"},
	SignatureHelpUnavailable:    {"No running language server supports signature help.", "当前运行的语言服务器不支持签名提示。", "実行中の言語サーバーでシグネチャ ヘルプを利用できません。"},
	SignatureHelpNone:           {"No signature help at the cursor.", "光标处没有签名提示。", "カーソル位置にシグネチャ ヘルプがありません。"},
	SignatureHelpFailed:         {"Could not get signature help.", "无法获取签名提示。", "シグネチャ ヘルプを取得できませんでした。"},
	SignatureHelpOverload:       {"%d of %d", "%d / %d", "%d / %d"},
	QuickFixUnavailable:         {"No running language server supports quick fixes.", "当前运行的语言服务器不支持快速修复。", "実行中の言語サーバーでクイック修正を利用できません。"},
	QuickFixNone:                {"No quick fixes here.", "此处没有可用的快速修复。", "この位置にクイック修正がありません。"},
	QuickFixFailed:              {"Could not get quick fixes.", "无法获取快速修复。", "クイック修正を取得できませんでした。"},
	QuickFixPreferred:           {"Preferred", "首选", "推奨"},
	QuickFixDisabled:            {"Disabled", "不可用", "無効"},
	QuickFixCommand:             {"Requires running a command", "需要执行命令", "コマンドの実行が必要です"},
	QuickFixForeign:             {"Changes another file", "会修改其他文件", "別のファイルを変更します"},
	QuickFixResource:            {"Performs a file operation", "会执行文件操作", "ファイル操作を実行します"},
	QuickFixUnsupported:         {"Requires an unsupported workspace edit", "需要执行不受支持的工作区编辑", "未対応のワークスペース編集が必要です"},
	QuickFixStale:               {"The document has changed.", "文档已更改。", "ドキュメントが変更されました。"},
	QuickFixInvalid:             {"The fix contains invalid or overlapping text edits.", "此修复包含无效或重叠的文本编辑。", "修正に無効または重複するテキスト編集が含まれています。"},
	QuickFixNoEdit:              {"No text edits available", "没有可用的文本编辑", "適用できるテキスト編集がありません"},
	RelatedFileUnavailable:      {"Open a Go, C, C++, Objective-C, or TypeScript file to find related files.", "打开 Go、C、C++、Objective-C 或 TypeScript 文件以查找关联文件。", "関連ファイルを探すには Go、C、C++、Objective-C、TypeScript のファイルを開いてください。"},
	RelatedFileNone:             {"No related file found.", "未找到关联文件。", "関連ファイルが見つかりません。"},
	RelatedFileOffline:          {"Connect to the remote host to find related files.", "连接到远程主机以查找关联文件。", "関連ファイルを探すにはリモートホストに接続してください。"},
	RelatedFileFailed:           {"Could not look for related files.", "无法查找关联文件。", "関連ファイルを検索できませんでした。"},
	RelatedFilePick:             {"Choose a related file", "选择关联文件", "関連ファイルを選択"},
	LineEndCursorsUnavailable:   {"Open an editable text buffer to add cursors at line ends.", "打开可编辑的文本缓冲区以在行尾添加光标。", "行末にカーソルを追加するには編集可能なテキストを開いてください。"},
	LineEndCursorsLimit:         {"Select up to %d visible lines to add cursors at line ends.", "在行尾添加光标时最多可选择 %d 个可见行。", "行末にカーソルを追加するには、表示されている行を %d 行まで選択してください。"},
	MinifyJSONUnavailable:       {"Open an editable JSON document to minify it.", "打开可编辑的 JSON 文档以进行压缩。", "圧縮するには編集可能な JSON ドキュメントを開いてください。"},
	MinifyJSONTooLarge:          {"Minify JSON requires a full buffer of up to %d KiB.", "压缩 JSON 需要不超过 %d KiB 的全文缓冲区。", "JSON の圧縮には %d KiB 以下の全文バッファーが必要です。"},
	MinifyJSONInvalid:           {"Invalid JSON in the document.", "文档中的 JSON 无效。", "ドキュメントに無効な JSON が含まれています。"},
	EditorConfigUnavailable:     {"Open a local folder to use EditorConfig.", "打开本地文件夹以使用 EditorConfig。", "EditorConfig を使用するにはローカルフォルダーを開いてください。"},
	EditorConfigEnabled:         {"EditorConfig is enabled for this folder.", "已为此文件夹启用 EditorConfig。", "このフォルダーの EditorConfig を有効にしました。"},
	EditorConfigDisabled:        {"EditorConfig is disabled for this folder.", "已为此文件夹停用 EditorConfig。", "このフォルダーの EditorConfig を無効にしました。"},
	EditorConfigCharsetMismatch: {"The file could not be read as %s. Its original encoding was kept.", "无法以 %s 读取文件。已保留原始编码。", "%s としてファイルを読み込めませんでした。元のエンコーディングを保持しました。"},
	EditorConfigPrefTitle:       {"EditorConfig", "EditorConfig", "EditorConfig"},
	EditorConfigPrefDescription: {"Apply .editorconfig rules when opening or saving local files in this folder.", "在此文件夹中打开或保存本地文件时应用 .editorconfig 规则。", "このフォルダー内のローカルファイルを開くか保存するときに .editorconfig のルールを適用します。"},
}

func Wave2A(key Wave2AMessage, args ...any) string {
	return In(i18n.Locale()).Wave2A(key, args...)
}

func (msgs Messages) Wave2A(key Wave2AMessage, args ...any) string {
	lang, _, _ := strings.Cut(i18n.Normalize(msgs.locale), "-")
	column := 0
	switch lang {
	case "zh":
		column = 1
	case "ja":
		column = 2
	}
	msg := wave2aMessages[key][column]
	if len(args) != 0 {
		return fmt.Sprintf(msg, args...)
	}
	return msg
}
