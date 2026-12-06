package locales

import (
	"fmt"
	"strings"

	"github.com/egoist/mygo/i18n"
)

type Wave2AMessage uint8

const (
	EditorConfig Wave2AMessage = iota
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
	EditorConfig:                {"Use EditorConfig for This Folder", "对此文件夹使用 EditorConfig", "このフォルダーで EditorConfig を使用"},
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
