/// 交给系统识别器的常用英文词(`AnalysisContext.contextualStrings`):中文句子里夹的产品名、编程术语、缩写。
///
/// SDK 的说明(Speech.swiftinterface 的文档注释):每条一两个词,总数不超过 100。
enum EnglishVocabulary {
    static let products = [
        "Vela", "SwiftUI", "Xcode", "GitHub", "Docker", "Kubernetes", "Figma", "Notion", "Slack", "Cursor",
        "Claude", "ChatGPT", "Gemini", "Chrome", "Safari", "Android", "iPhone", "macOS", "Linux", "Redis",
        "PostgreSQL", "Telegram", "Homebrew", "Obsidian", "Vercel", "Gradle", "Jira", "Zoom", "Spotify", "WebKit"
    ]

    static let terms = [
        "Swift", "Python", "TypeScript", "JavaScript", "Kotlin", "React", "Markdown", "JSON", "commit", "push",
        "merge", "rebase", "branch", "worktree", "bug", "debug", "token", "prompt", "agent", "actor",
        "async", "callback", "cache", "hook", "lint", "review", "deploy", "build", "release", "log",
        "diff", "schema", "server", "client", "backend", "webhook", "runtime", "workflow", "view", "refactor"
    ]

    /// 逐字母念的缩写
    static let abbreviations = [
        "API", "SDK", "UI", "URL", "PR", "CI", "CLI", "IDE", "SQL", "CSS",
        "HTML", "HTTP", "SSH", "DNS", "MCP", "LLM", "GPT", "CPU", "GPU", "PDF",
        "USB", "ASR", "TTS", "OCR", "VPN", "AI", "QA"
    ]

    static let all = products + terms + abbreviations
}
