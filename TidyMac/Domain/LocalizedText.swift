import Foundation

/// 跨语言拼接文字时用的小工具。
///
/// 规矩是「不要拼句子」；但把几句**完整的**句子连成一段是可以的，只是连接方式随语言不同：
/// 中文、日文句与句之间不加空格，其他语言要加。
enum LocalizedText {
    /// 当前界面实际使用的语言是否「句间不留空格」。
    static var joinsSentencesWithoutSpace: Bool {
        let language = Bundle.main.preferredLocalizations.first ?? "zh-Hans"
        return language.hasPrefix("zh") || language.hasPrefix("ja")
    }

    /// 把几句完整的句子连成一段。
    static func sentences(_ parts: [String]) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: joinsSentencesWithoutSpace ? "" : " ")
    }
}
