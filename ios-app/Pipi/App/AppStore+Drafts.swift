import Foundation
import PipiStorage

extension AppStore {
    func saveDraft(_ text: String, for key: SessionKey, immediately: Bool = false) {
        drafts[key] = text.isEmpty ? nil : text
        saves[key]?.cancel()
        saves[key] = Task {
            do {
                try await draftStore.edit(text, for: key, immediately: immediately)
            } catch is CancellationError {
                return
            } catch {
                lastAlertMessage = "草稿未写入本机，请检查可用空间。"
                appendDiagnosticLog("草稿保存失败")
            }
            if !Task.isCancelled { saves[key] = nil }
        }
    }

    func flushDrafts() {
        for key in saves.keys { saveDraft(drafts[key] ?? "", for: key, immediately: true) }
    }

    func clearDrafts() async {
        for save in saves.values { save.cancel() }
        saves.removeAll()
        do {
            try await draftStore.clear()
            drafts.removeAll()
        } catch {
            lastAlertMessage = "无法清空草稿，请重试。"
        }
    }
}
