import SwiftUI

struct WorkflowSettings: View {
    @Bindable var state: AppState
    @AppStorage(FocusRequest.enabledKey) private var focus = false
    @AppStorage(EmojiBoard.enabledKey) private var suggestEmoji = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Auto", isOn: $state.autoMode)
            Text("Run one-click steps as they come up, including reruns and autofix. Plans still need your approval before you can start a build or draft an ADR.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            Toggle("Copilot Focus", isOn: $focus)
            Text("Ask Copilot which item to work on when the board changes. Focus sends titles and workflow status, even with Auto off. Choose repositories and where to run in Agents > Focus.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Toggle("Suggest emoji", isOn: $suggestEmoji)
            Text("Send board titles to Copilot even with Auto off. Suggestions stay faded until you accept them. Choose repositories and where to run in Agents > Emoji.")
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
