/// What has to wait while a post is going out. The buttons and the actions behind them ask the same rule.
public enum BusyRule: CaseIterable, Sendable {
    case clearHistory, removeAllData, changeStep, installUpdate, quit

    /// Why it has to wait; nil when it may go ahead.
    public func refusal(publishing: Bool) -> String? {
        guard publishing else { return nil }
        switch self {
        case .clearHistory: return "正在發佈，請等發佈完成再清除"
        case .removeAllData: return "正在發佈，請等發佈完成再移除"
        case .changeStep: return "正在發佈，請等發佈完成再換步驟"
        case .installUpdate: return "正在發佈，完成後才能更新。"
        case .quit: return "正在發佈。現在結束的話，還沒送出的照片不會發出；正在送出的那一則可能變成「未確認是否發出」，要到 Instagram 查看。請等發佈完成再結束。"
        }
    }
}
