package locales

import "github.com/egoist/mygo/i18n"

// Wave2BMessages are read only by the commands and their active surfaces.
type Wave2BMessages struct {
	QuickLook, QuickLookSelect, QuickLookFolder, QuickLookRemote, QuickLookUnavailable, QuickLookFailed string
	OpenScratchpad, Scratchpad, ScratchpadOpenElsewhere, ScratchpadTooLarge, ScratchpadNotText          string
	ScratchpadReadFailed, ScratchpadSaveFailed, ScratchpadChanged, ScratchpadDiscard, ScratchpadClose   string
	RunTask, TaskReading, TaskLocal, TaskNone, TaskReadFailed, TaskBadManifest, TaskChanged             string
	TaskMissingTool, TaskWindowsTool, TaskExited, TaskStartFailed                                       string
	SnippetWorkspace, SnippetUser, SnippetPlugin, SnippetReadFailed                                     string
}

func (msgs Messages) Wave2B() Wave2BMessages {
	lang := msgs.locale
	switch lang {
	case "", "en", "zh-Hans", "ja":
	default:
		lang = i18n.Match([]string{lang}, []string{"en", "zh-Hans", "ja"})
	}
	switch lang {
	case "zh-Hans":
		return Wave2BMessages{
			QuickLook:               "快速查看",
			QuickLookSelect:         "在资源管理器中选择一个文件以使用快速查看。",
			QuickLookFolder:         "请选择文件。快速查看无法预览文件夹。",
			QuickLookRemote:         "将远程文件下载到本机后再使用快速查看。",
			QuickLookUnavailable:    "无法打开「%s」。请确认它是可读取的本地文件。",
			QuickLookFailed:         "快速查看无法预览「%s」。",
			OpenScratchpad:          "打开草稿本",
			Scratchpad:              "草稿本",
			ScratchpadOpenElsewhere: "草稿本已在另一个项目窗口中打开。",
			ScratchpadTooLarge:      "草稿本最多可保存 128 KiB 的文本。",
			ScratchpadNotText:       "草稿本需要 UTF-8 纯文本。",
			ScratchpadReadFailed:    "无法读取草稿本。%s",
			ScratchpadSaveFailed:    "无法保存草稿本。重试前请检查数据目录。%s",
			ScratchpadChanged:       "磁盘上的草稿本已更改。请先复制当前编辑内容，再重新打开草稿本。",
			ScratchpadDiscard:       "要关闭草稿本并放弃未保存的更改吗？",
			ScratchpadClose:         "关闭",
			RunTask:                 "运行项目任务…",
			TaskReading:             "正在读取项目任务…",
			TaskLocal:               "打开本地项目文件夹后即可运行项目任务。",
			TaskNone:                "当前项目没有可运行的任务。",
			TaskReadFailed:          "无法读取项目任务。%s",
			TaskBadManifest:         "已跳过 %s。%s",
			TaskChanged:             "%s 在选择任务时发生了更改。请重新打开项目任务。",
			TaskMissingTool:         "在 PATH 中找不到 %s。请安装后重试。",
			TaskWindowsTool:         "在 PATH 中找不到 %s 的可执行程序。请安装对应的 .exe 文件后重试。",
			TaskExited:              "任务退出，退出码为 %d。",
			TaskStartFailed:         "无法启动任务。%s",
			SnippetWorkspace:        "工作区",
			SnippetUser:             "个人",
			SnippetPlugin:           "插件",
			SnippetReadFailed:       "无法读取%s代码片段文件 %s。%s",
		}
	case "ja":
		return Wave2BMessages{
			QuickLook:               "クイックルック",
			QuickLookSelect:         "クイックルックで表示するファイルをエクスプローラーで1つ選択してください。",
			QuickLookFolder:         "クイックルックで表示するファイルを選択してください。フォルダーはプレビューできません。",
			QuickLookRemote:         "リモートファイルをダウンロードしてからクイックルックで表示してください。",
			QuickLookUnavailable:    "「%s」を開けません。読み取り可能なローカルファイルか確認してください。",
			QuickLookFailed:         "クイックルックで「%s」をプレビューできません。",
			OpenScratchpad:          "スクラッチパッドを開く",
			Scratchpad:              "スクラッチパッド",
			ScratchpadOpenElsewhere: "スクラッチパッドは別のプロジェクトウィンドウで開いています。",
			ScratchpadTooLarge:      "スクラッチパッドに保存できるテキストは最大 128 KiB です。",
			ScratchpadNotText:       "スクラッチパッドには UTF-8 のプレーンテキストを使用してください。",
			ScratchpadReadFailed:    "スクラッチパッドを読み込めません。%s",
			ScratchpadSaveFailed:    "スクラッチパッドを保存できません。データフォルダーを確認して再試行してください。%s",
			ScratchpadChanged:       "ディスク上のスクラッチパッドが変更されました。編集中のテキストをコピーしてから開き直してください。",
			ScratchpadDiscard:       "保存していない変更を破棄してスクラッチパッドを閉じますか？",
			ScratchpadClose:         "閉じる",
			RunTask:                 "プロジェクトタスクを実行…",
			TaskReading:             "プロジェクトタスクを読み込み中…",
			TaskLocal:               "プロジェクトタスクを実行するには、ローカルのプロジェクトフォルダーを開いてください。",
			TaskNone:                "このプロジェクトに実行できるタスクはありません。",
			TaskReadFailed:          "プロジェクトタスクを読み込めません。%s",
			TaskBadManifest:         "%s をスキップしました。%s",
			TaskChanged:             "タスクの選択中に %s が変更されました。タスク一覧を開き直してください。",
			TaskMissingTool:         "%s が PATH に見つかりません。インストールして再試行してください。",
			TaskWindowsTool:         "%s の実行ファイルが PATH に見つかりません。対応する .exe をインストールして再試行してください。",
			TaskExited:              "タスクが終了しました。終了コードは %d です。",
			TaskStartFailed:         "タスクを開始できません。%s",
			SnippetWorkspace:        "ワークスペース",
			SnippetUser:             "ユーザー",
			SnippetPlugin:           "プラグイン",
			SnippetReadFailed:       "%s のスニペットファイル %s を読み込めません。%s",
		}
	default:
		return Wave2BMessages{
			QuickLook:               "Quick Look",
			QuickLookSelect:         "Select one file in the Explorer to use Quick Look.",
			QuickLookFolder:         "Choose a file. Quick Look cannot preview folders here.",
			QuickLookRemote:         "Download the remote file to use Quick Look.",
			QuickLookUnavailable:    "Could not open %s. Check that it is a readable local file.",
			QuickLookFailed:         "Quick Look could not preview %s.",
			OpenScratchpad:          "Open Scratchpad",
			Scratchpad:              "Scratchpad",
			ScratchpadOpenElsewhere: "The scratchpad is open in another project window.",
			ScratchpadTooLarge:      "The scratchpad can hold up to 128 KiB of text.",
			ScratchpadNotText:       "The scratchpad requires UTF-8 plain text.",
			ScratchpadReadFailed:    "Could not read the scratchpad. %s",
			ScratchpadSaveFailed:    "Could not save the scratchpad. Check the data folder and try again. %s",
			ScratchpadChanged:       "The scratchpad changed on disk. Copy your edits before reopening it.",
			ScratchpadDiscard:       "Discard the unsaved changes and close the scratchpad?",
			ScratchpadClose:         "Close",
			RunTask:                 "Run Project Task…",
			TaskReading:             "Reading project tasks…",
			TaskLocal:               "Open a local project folder to run project tasks.",
			TaskNone:                "This project has no tasks to run.",
			TaskReadFailed:          "Could not read project tasks. %s",
			TaskBadManifest:         "Skipped %s. %s",
			TaskChanged:             "%s changed while you were choosing a task. Reopen Project Tasks.",
			TaskMissingTool:         "Could not find %s on PATH. Install it and try again.",
			TaskWindowsTool:         "Could not find a native %s executable on PATH. Install its .exe and try again.",
			TaskExited:              "Task exited with code %d.",
			TaskStartFailed:         "Could not start the task. %s",
			SnippetWorkspace:        "Workspace",
			SnippetUser:             "User",
			SnippetPlugin:           "Plugin",
			SnippetReadFailed:       "Could not read %s snippets in %s. %s",
		}
	}
}
