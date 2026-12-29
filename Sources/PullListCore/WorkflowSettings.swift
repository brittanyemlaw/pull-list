import SwiftUI

struct WorkflowSettings: View {
    @Bindable var state: AppState
    @AppStorage(FocusRequest.enabledKey) private var focus = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Auto", isOn: $state.autoMode)
            Text("Run one-click steps as they come up, including reruns and autofix. Plans still need your approval before you can start a build or draft an ADR.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            Toggle("Copilot Prioritize", isOn: $focus)
            Text("Rank up to five items and highlight one at a time as you work. Copilot gets titles and workflow status, even with Auto off. Choose repositories and where to run in Agents > Prioritize.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Request Copilot reviews", isOn: $state.workflow.requestsCopilot)
            Text("Offer to request a missing or stale review. Auto sends the request for you. Existing reviews and findings still count when this is off.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Group Codespace tests by emoji", isOn: $state.workflow.groupsEmojiTests)
            Text("Test pull requests together when they share an emoji and their repositories have the same owner. Set up testing in Codespaces.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            Toggle("Batch issues for rollout", isOn: $state.workflow.rolloutBatching)
            Text("Show rollout actions instead of planning and building once a linked pull request merges or you batch the issue. Turning this off keeps saved batches.")
                .font(.caption)
                .foregroundStyle(.secondary)
            LabeledContent("Hidden issue types") {
                TextField("None", text: $state.workflow.hiddenIssueTypes)
            }
            Text("Separate names with commas (for example, Epic, Initiative), or leave blank to show all issue types. Changes apply on the next refresh. Eligible sub-issues still appear.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            CheckLaneImportView(state: state)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(20)
    }
}
